//! 操作这台电脑（ADR-0031）：点击与按键、打开、命令，以及屏幕是否锁着。该不该做由核心判断。

mod commands;
mod input;
mod keyboard;
mod workspace;

use std::sync::Arc;

use amai_node_core::platform::{ControlSources, SessionLock};

pub use commands::PowerShellCommandHost;
pub use input::SystemInputPoster;
pub use workspace::SystemWorkspace;

use super::secure_input::is_user_desktop_active;
use super::system_events::is_session_open;

pub(super) fn sources() -> ControlSources {
    ControlSources {
        session: Arc::new(SystemSessionLock),
        input: Arc::new(SystemInputPoster),
        workspace: Arc::new(SystemWorkspace),
        commands: Arc::new(PowerShellCommandHost),
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemSessionLock;

impl SessionLock for SystemSessionLock {
    /// 锁屏、切换到别的用户、远程桌面断开，以及 UAC 的提示：那是一个单独的桌面，只有用户能回答。
    fn is_locked(&self) -> bool {
        !is_session_open() || !is_user_desktop_active()
    }
}
