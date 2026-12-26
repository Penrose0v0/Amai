use amai_contract::node::OpenAtLogin;
use amai_node_core::instance::Instance;
use amai_node_core::node::shell::ShellError;
use amai_node_platform::macos::login_item::{self, LoginItemStatus};

/// 系统按包标识登记正在运行的应用包，不需要别的。
pub(crate) struct LoginItem;

impl LoginItem {
    pub fn new(_: &Instance) -> Self {
        Self
    }

    pub fn status(&self) -> OpenAtLogin {
        to_message(login_item::status())
    }

    pub fn set(&self, enabled: bool) -> Result<OpenAtLogin, ShellError> {
        login_item::set(enabled).map(to_message).map_err(|error| ShellError(error.to_string()))
    }
}

/// 系统设置的"登录项"。
pub(crate) fn open_settings() -> Result<(), ShellError> {
    login_item::open_settings();
    Ok(())
}

fn to_message(status: LoginItemStatus) -> OpenAtLogin {
    match status {
        LoginItemStatus::Off => OpenAtLogin::Off,
        LoginItemStatus::On => OpenAtLogin::On,
        LoginItemStatus::RequiresApproval => OpenAtLogin::RequiresApproval,
        LoginItemStatus::Unavailable => OpenAtLogin::Unavailable,
    }
}
