//! 登录时自动打开。
//!
//! 登记由 macOS 保存（系统设置的"登录项"里看得到，也能在那里关掉），这里不另存一份：每次都重新读，以系统里的为准。

use std::path::Path;

use objc2::rc::autoreleasepool;
use objc2_foundation::{NSBundle, NSError};
use objc2_service_management::{SMAppService, SMAppServiceStatus};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LoginItemStatus {
    Off,
    On,
    /// 登记了，但用户（或管理者）在系统设置里不允许：要到那里打开，见 [`open_settings`]。
    RequiresApproval,
    /// 这个副本不能登记：不是一个应用包（命令行程序），或者正从只读的卷上运行。
    Unavailable,
}

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum LoginItemError {
    #[error("this copy cannot be opened at login")]
    Unavailable,
    /// 系统给出的说明，可以直接显示给用户。
    #[error("{0}")]
    Failed(String),
}

pub fn status() -> LoginItemStatus {
    autoreleasepool(|_| if can_register() { registered_status() } else { LoginItemStatus::Unavailable })
}

/// 登记或取消，返回之后的状态。阻塞调用。
///
/// 成败以结果为准：登记之后还要用户允许时系统也会报错，那由 [`LoginItemStatus::RequiresApproval`] 说明，不算失败。
pub fn set(is_enabled: bool) -> Result<LoginItemStatus, LoginItemError> {
    autoreleasepool(|_| {
        if !can_register() {
            return Err(LoginItemError::Unavailable);
        }
        // SAFETY: 没有调用条件。
        let result = unsafe {
            let service = SMAppService::mainAppService();
            if is_enabled { service.registerAndReturnError() } else { service.unregisterAndReturnError() }
        };
        settle(is_enabled, registered_status(), result.map_err(|error| describe(&error)))
    })
}

/// 打开系统设置的"登录项"。
pub fn open_settings() {
    // SAFETY: 没有调用条件。
    autoreleasepool(|_| unsafe { SMAppService::openSystemSettingsLoginItems() });
}

fn settle(
    is_enabled: bool,
    status: LoginItemStatus,
    result: Result<(), String>,
) -> Result<LoginItemStatus, LoginItemError> {
    let is_registered = status != LoginItemStatus::Off;
    match result {
        Err(reason) if is_registered != is_enabled => Err(LoginItemError::Failed(reason)),
        _ => Ok(status),
    }
}

fn registered_status() -> LoginItemStatus {
    // SAFETY: 没有调用条件。
    match unsafe { SMAppService::mainAppService().status() } {
        SMAppServiceStatus::Enabled => LoginItemStatus::On,
        SMAppServiceStatus::RequiresApproval => LoginItemStatus::RequiresApproval,
        // 从来没有登记过时是 `NotFound`，取消之后是 `NotRegistered`。
        _ => LoginItemStatus::Off,
    }
}

fn describe(error: &NSError) -> String {
    error.localizedDescription().to_string()
}

/// 登记的是应用包所在的位置，下次登录时系统到那里去找它。
fn can_register() -> bool {
    let bundle = NSBundle::mainBundle();
    let path = bundle.bundlePath().to_string();
    bundle.bundleIdentifier().is_some() && path.ends_with(".app") && !is_on_read_only_volume(Path::new(&path))
}

/// 从磁盘映像里直接运行，或者没有移动过、被系统转移到临时的只读位置运行（App Translocation）：退出之后那个位置就没有了。
fn is_on_read_only_volume(path: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;

    let Ok(path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else { return true };
    let mut volume = std::mem::MaybeUninit::<libc::statfs>::uninit();
    // SAFETY: 路径以空字符结尾，`volume` 是有效的输出位置。
    if unsafe { libc::statfs(path.as_ptr(), volume.as_mut_ptr()) } != 0 {
        return true;
    }
    // SAFETY: 调用成功时系统已经填好了它。
    unsafe { volume.assume_init() }.f_flags & libc::MNT_RDONLY as u32 != 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_resulting_state_decides_success() {
        use LoginItemStatus::{Off, On, RequiresApproval};
        let failed = || Err("denied".to_owned());
        assert_eq!(settle(true, On, Ok(())), Ok(On));
        assert_eq!(settle(true, RequiresApproval, failed()), Ok(RequiresApproval));
        assert_eq!(settle(true, Off, failed()), Err(LoginItemError::Failed("denied".into())));
        assert_eq!(settle(false, Off, failed()), Ok(Off));
        assert_eq!(settle(false, On, failed()), Err(LoginItemError::Failed("denied".into())));
    }

    #[test]
    fn a_command_line_program_never_registers() {
        assert_eq!(status(), LoginItemStatus::Unavailable);
        assert_eq!(set(true), Err(LoginItemError::Unavailable));
        assert_eq!(set(false), Err(LoginItemError::Unavailable));
    }

    #[test]
    fn read_only_volumes_are_recognized() {
        // 系统卷始终是只读挂载的；临时目录在数据卷上。
        assert!(is_on_read_only_volume(Path::new("/System/Library")));
        assert!(!is_on_read_only_volume(&std::env::temp_dir()));
        assert!(is_on_read_only_volume(Path::new("/nonexistent")));
    }
}
