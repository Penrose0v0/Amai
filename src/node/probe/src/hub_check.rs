//! `hub-check`：对一个隔离的真实 Hub，走一遍 Node 连接它要经过的步骤，逐项报告。
//!
//! 会登记、吊销设备并写入合成数据。Hub 上已经有别的设备时拒绝运行：那是有人在用的实例。

mod everyday;
mod network;
mod node;
mod report;

use std::process::ExitCode;

use amai_node_core::hub::endpoint::HostPort;
use amai_node_core::hub::testing::{Invitation, IsolatedHub};

use report::{Failure, Report, ensure};

pub const USAGE: &str = "\
用法：
  amai-node-probe hub-check --hub-bin <amai-hub 程序> [--json]
      自己启动隔离的 Hub，检查同机与经网络两种连接，以及它崩溃又重新启动之后。
  amai-hub pair --json | amai-node-probe hub-check --hub <主机:端口> [--json]
      检查经网络连接的 Hub，可以在另一台机器上。配对信息从标准输入读。
  amai-node-probe hub-check --hub <socket 路径> --data-dir <Hub 的数据目录> [--json]
      检查同一台机器上的 Hub，和应用一样自动登记。

Hub 要是隔离的空实例：已经登记过设备时拒绝运行。";

enum Target {
    Launch(String),
    Network(HostPort),
    #[cfg(unix)]
    Local {
        socket: String,
        data_directory: String,
    },
}

fn parse(mut arguments: impl Iterator<Item = String>) -> Option<(Target, bool)> {
    let (mut binary, mut hub, mut data_directory, mut json) = (None, None, None, false);
    while let Some(argument) = arguments.next() {
        match argument.as_str() {
            "--hub-bin" => binary = Some(arguments.next()?),
            "--hub" => hub = Some(arguments.next()?),
            "--data-dir" => data_directory = Some(arguments.next()?),
            "--json" => json = true,
            _ => return None,
        }
    }
    let target = match (binary, hub, data_directory) {
        (Some(binary), None, None) => Target::Launch(binary),
        (None, Some(address), None) => Target::Network(HostPort::from_typed(&address).ok()?),
        #[cfg(unix)]
        (None, Some(socket), Some(data_directory)) => Target::Local { socket, data_directory },
        _ => return None,
    };
    Some((target, json))
}

/// 全部通过时是 0，有没通过的是 1，没有条件检查时是 2。
pub async fn run(arguments: impl Iterator<Item = String>) -> ExitCode {
    let Some((target, json)) = parse(arguments) else {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    let mut report = Report::new(json);
    if let Err(error) = check(target, &mut report).await {
        eprintln!("hub-check: {error}");
        return ExitCode::from(2);
    }
    report.finish()
}

async fn check(target: Target, report: &mut Report) -> Result<(), Failure> {
    match target {
        Target::Launch(binary) => {
            #[cfg(unix)]
            {
                let hub = IsolatedHub::launch(&binary).await?;
                local::check(report, hub.socket(), &hub.data_directory()).await?;
            }
            // 另一个空的 Hub：上面那个已经有一台设备了。
            let mut hub = IsolatedHub::launch(&binary).await?;
            let invitation = hub.invite(&["sensor", "owner"]).await?;
            network::check(report, invitation, Some(&mut hub)).await
        }
        Target::Network(address) => {
            let printed = std::io::read_to_string(std::io::stdin())?;
            let invitation =
                Invitation::parse(&printed, Some(&address)).ok_or("标准输入不是 `amai-hub pair --json` 的输出")?;
            network::check(report, invitation, None).await
        }
        #[cfg(unix)]
        Target::Local { socket, data_directory } => local::check(report, socket.into(), data_directory.as_ref()).await,
    }
}

/// 有人用的实例上什么都不做。
fn refuse_in_use(other_devices: usize) -> Result<(), Failure> {
    ensure(other_devices == 0, "这个 Hub 上已经登记过设备，只对隔离的空实例运行")
}

/// 同一台机器上的 Hub。
#[cfg(unix)]
mod local {
    use std::path::{Path, PathBuf};
    use std::sync::Arc;

    use amai_node_core::hub::auth::{Enrollment, LocalTokenAuthenticator};
    use amai_node_core::hub::{HubClient, HubEndpoint};

    use super::node::{Node, devices};
    use super::report::{Failure, Report, ensure};

    pub async fn check(report: &mut Report, socket: PathBuf, data_directory: &Path) -> Result<(), Failure> {
        let endpoint = HubEndpoint::UnixSocket(socket);
        // 登记之前先用 Hub 本机的管理身份看一眼：它本来就在，不会留下什么。
        let admin = HubClient::new(endpoint.clone(), Arc::new(LocalTokenAuthenticator::new(data_directory)));
        super::refuse_in_use(devices(&admin).await?.len())?;

        report.group("同机");
        let node = Node::new(endpoint, Enrollment::Local(LocalTokenAuthenticator::new(data_directory)));
        if report.check("自动登记，能上报也能查询", registers_itself(&node)).await {
            super::everyday::check(report, &node).await;
            super::everyday::check_storage(report, &node).await;
        }
        Ok(())
    }

    async fn registers_itself(node: &Node) -> Result<(), Failure> {
        node.statistics().await?;
        let devices = node.devices().await?;
        let [device] = devices.as_slice() else { return Err(format!("登记了 {} 台设备", devices.len()).into()) };
        let mut roles = device.roles.clone();
        roles.sort();
        ensure(roles == ["owner", "sensor"], format!("角色是 {roles:?}"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn target(arguments: &[&str]) -> Option<(Target, bool)> {
        parse(arguments.iter().map(ToString::to_string))
    }

    #[test]
    fn each_form_of_the_command_is_recognized() {
        assert!(matches!(target(&["--hub-bin", "amai-hub", "--json"]), Some((Target::Launch(_), true))));
        let Some((Target::Network(address), false)) = target(&["--hub", "mini.local"]) else { panic!("not a hub") };
        assert_eq!(address.to_string(), "mini.local:47800");
        #[cfg(unix)]
        assert!(matches!(target(&["--hub", "/tmp/h.sock", "--data-dir", "/tmp/hub"]), Some((Target::Local { .. }, _))));
    }

    #[test]
    fn anything_else_is_refused() {
        for arguments in
            [&[][..], &["--hub"], &["--hub", "/tmp/h.sock"], &["--hub", "a", "--hub-bin", "b"], &["--verbose"]]
        {
            assert!(target(arguments).is_none(), "{arguments:?}");
        }
    }
}
