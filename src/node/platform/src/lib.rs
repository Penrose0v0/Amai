//! 平台适配层：`amai_node_core::platform` 里各接口在 macOS 与 Windows 上的实现。
//!
//! 只取数据，不做决定（见接口的约定）。两个平台各在自己的模块里，互不引用。

#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

use std::path::{Path, PathBuf};

use amai_node_core::agent::LocalAgent;
use amai_node_core::instance::{Environment, Instance};

#[cfg(target_os = "macos")]
pub use macos::{device, instance, own_app_id, platform, preferences, uid};
#[cfg(windows)]
pub use windows::{device, instance, own_app_id, platform, preferences, uid};

/// 与这个程序装在一起的 `amai-hub`。
pub fn bundled_hub() -> PathBuf {
    beside_own("amai-hub")
}

/// 装在这台设备上的 Amai Agent。目前只支持 macOS：它的后台服务由 launchd 管理。
///
/// 正式安装只用装在一起的那一份程序与固定的数据目录。别的实例可以用环境变量换掉，开发与隔离验证时不碰到装好的那一份。
pub fn local_agent(instance: &Instance, user_home: &Path, environment: Environment) -> Option<LocalAgent> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let own = |name| if instance.is_official() { None } else { environment(name).map(PathBuf::from) };
    let bundled = own("AMAI_AGENT_BIN").or_else(|| Some(beside_own("amai-agent")).filter(|path| path.is_file()));
    let shell = environment("SHELL").unwrap_or_else(|| "/bin/zsh".into()).into();
    let mut agent = LocalAgent::of_instance(instance, user_home, bundled, shell);
    if let Some(home) = own("AMAI_AGENT_HOME") {
        agent.home = home;
    }
    Some(agent)
}

/// 启动附带的 `amai-mcp` 的命令：装在这台设备上的 Agent 经它读个人记忆。没有附带时为 `None`。
pub fn mcp_forwarder(instance: &Instance, environment: Environment) -> Option<Vec<String>> {
    if !instance.is_official()
        && let Some(command) = environment("AMAI_MCP_COMMAND")
    {
        return Some(command.split_whitespace().map(str::to_owned).collect());
    }
    let bundled = Some(beside_own("amai-mcp")).filter(|path| path.is_file())?;
    Some(vec![bundled.to_str()?.to_owned()])
}

/// 这个程序是经符号链接启动的时，看它真正所在的位置。
fn beside_own(name: &str) -> PathBuf {
    let own = std::env::current_exe().and_then(|path| path.canonicalize()).unwrap_or_default();
    own.with_file_name(format!("{name}{}", std::env::consts::EXE_SUFFIX))
}
