//! 操作这台 Mac（ADR-0031）：点击与按键、打开、命令，以及屏幕是否锁着。该不该做由核心判断。

mod commands;
mod input;
mod keyboard;
mod workspace;

use std::sync::Arc;

use amai_node_core::platform::{ControlSources, SessionLock};
use objc2::rc::autoreleasepool;
use objc2_core_foundation::{CFBoolean, CFString};
use objc2_core_graphics::CGSessionCopyCurrentDictionary;

pub use commands::ZshCommandHost;
pub use input::SystemInputPoster;
pub use keyboard::layout_key;
pub use workspace::SystemWorkspace;

use super::{cf, system_events};

pub(super) fn sources() -> ControlSources {
    ControlSources {
        session: Arc::new(SystemSessionLock),
        input: Arc::new(SystemInputPoster),
        workspace: Arc::new(SystemWorkspace),
        commands: Arc::new(ZshCommandHost),
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemSessionLock;

impl SessionLock for SystemSessionLock {
    fn is_locked(&self) -> bool {
        autoreleasepool(|_| system_events::is_screen_locked() || !is_on_console())
    }
}

/// 快速切换到别的用户之后，这个会话还在运行，屏幕却是别人的。
fn is_on_console() -> bool {
    let key = CFString::from_static_str("kCGSSessionOnConsoleKey");
    CGSessionCopyCurrentDictionary()
        .and_then(|session| cf::entry::<CFBoolean>(&session, &key))
        .is_none_or(|on_console| on_console.as_bool())
}
