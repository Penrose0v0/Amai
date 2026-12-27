//! 什么都做不到的设备：屏幕是合成的（验证工具）、或者不该被操作时用它，免得合成的画面引来真正的点击与命令。

use std::io;
use std::path::Path;
use std::sync::Arc;

use super::keys::{KeyStroke, TypingStep};
use crate::geometry::Point;
use crate::platform::{
    CommandHost, ControlSources, FileFacts, InputError, InputPoster, InstalledApp, MouseButton, OpenError, OpenTarget,
    RunningCommand, SessionLock, Workspace,
};

struct Inert;

/// 总是锁着，没有应用，命令启动不了。
pub fn inert() -> ControlSources {
    let inert = Arc::new(Inert);
    ControlSources { session: inert.clone(), input: inert.clone(), workspace: inert.clone(), commands: inert }
}

impl SessionLock for Inert {
    fn is_locked(&self) -> bool {
        true
    }
}

impl InputPoster for Inert {
    fn click(&self, _: Point, _: MouseButton, _: u32) -> Result<(), InputError> {
        Err(InputError::Failed)
    }
    fn scroll(&self, _: Point, _: i32, _: i32) -> Result<(), InputError> {
        Err(InputError::Failed)
    }
    fn type_text(&self, _: u32, _: &[TypingStep], _: &dyn Fn() -> bool) -> Result<(), InputError> {
        Err(InputError::Failed)
    }
    fn press(&self, _: u32, _: &KeyStroke) -> Result<(), InputError> {
        Err(InputError::Failed)
    }
}

impl Workspace for Inert {
    fn applications(&self) -> Vec<InstalledApp> {
        Vec::new()
    }
    fn default_application(&self, _: &OpenTarget) -> Option<InstalledApp> {
        None
    }
    fn open(&self, _: Option<&OpenTarget>, _: &InstalledApp) -> Result<(), OpenError> {
        Err(OpenError)
    }
    fn inspect(&self, _: &Path) -> io::Result<FileFacts> {
        Err(io::ErrorKind::Unsupported.into())
    }
}

impl CommandHost for Inert {
    fn shell(&self) -> &'static str {
        if cfg!(windows) { "powershell" } else { "zsh" }
    }
    fn start(&self, _: &str, _: &Path) -> io::Result<Box<dyn RunningCommand>> {
        Err(io::ErrorKind::Unsupported.into())
    }
}
