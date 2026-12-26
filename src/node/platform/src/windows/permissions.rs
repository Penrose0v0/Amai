//! 系统权限。Windows 上的桌面应用截屏、读取界面都不需要用户另外授权。

use amai_node_core::platform::{Permission, PermissionSource, PermissionStatus};

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemPermissionSource;

impl PermissionSource for SystemPermissionSource {
    fn status(&self, _: Permission) -> PermissionStatus {
        PermissionStatus::NotRequired
    }

    fn request(&self, _: Permission) -> bool {
        true
    }

    fn open_settings(&self, _: Permission) {}
}
