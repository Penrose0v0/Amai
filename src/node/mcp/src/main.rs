//! `amai-mcp --client <名称>`：外部 Agent（Claude Desktop、Claude Code 等）以 stdio 启动的只读 MCP 入口（ADR-0008）。
//!
//! 它只找到 Hub 与这个客户端的令牌，再把自己换成 `amai-hub mcp`，由那边逐条转发 stdin 上的消息。令牌决定访问主体
//! `external:mcp:<名称>`；这里不签发令牌，也不打开数据库。
//!
//! stdout 只有 MCP 的消息，说明写在 stderr。

mod forward;

use std::process::ExitCode;

use amai_node_core::hub::location::{HubLocation, LocationInputs};
use amai_node_core::instance::{BaseDirectories, NodePaths, Os};
use forward::{Forward, Inputs};

/// 没有令牌、找不到程序等：重来也一样，要用户处理。
const CANNOT_FORWARD: u8 = 2;

fn main() -> ExitCode {
    let instance = amai_node_platform::instance(&environment);
    let Some(base) = BaseDirectories::from_environment(Os::CURRENT, &environment) else {
        eprintln!("amai-mcp: the home directory is unknown");
        return CANNOT_FORWARD.into();
    };
    let paths = NodePaths::locate(&instance, &base, Os::CURRENT, &environment);
    let preferences = match amai_node_platform::preferences(&instance, &paths) {
        Ok(preferences) => preferences,
        Err(error) => {
            eprintln!("amai-mcp: {error}");
            return CANNOT_FORWARD.into();
        }
    };
    let location = HubLocation::find(&LocationInputs {
        preferences,
        environment: &environment,
        instance: &instance,
        base: &base,
        paths: &paths,
        uid: amai_node_platform::uid(),
    });
    let arguments: Vec<_> = std::env::args_os().skip(1).collect();
    let forward = Forward::plan(&Inputs {
        arguments: &arguments,
        environment: &environment,
        instance: &instance,
        base: &base,
        paths: &paths,
        location: &location,
        bundled_hub: amai_node_platform::bundled_hub(),
    });
    let forward = match forward {
        Ok(forward) => forward,
        Err(reason) => {
            eprintln!("amai-mcp: {reason}");
            return CANNOT_FORWARD.into();
        }
    };
    let program = forward.program.display().to_string();
    match forward.run() {
        Ok(code) => code,
        Err(error) => {
            eprintln!("amai-mcp: cannot start {program}: {error}");
            ExitCode::FAILURE
        }
    }
}

fn environment(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|value| !value.is_empty())
}
