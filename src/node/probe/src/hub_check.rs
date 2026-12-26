//! `hub-check`：对一个隔离的真实 Hub，走一遍 Node 连接它要经过的步骤，逐项报告。
//!
//! 会登记、吊销设备并写入合成数据。Hub 上已经有别的设备时拒绝运行：那是有人在用的实例。

mod everyday;
mod network;
mod node;
mod report;

use amai_node_core::hub::endpoint::HostPort;
use amai_node_core::hub::testing::{Invitation, IsolatedHub, local_endpoint};

use crate::ProbeError;
use crate::options::Options;
use report::{Failure, Report, ensure};

enum Target {
    /// 自己启动隔离的 Hub，检查同机与经网络两种连接，以及它崩溃又重新启动之后。
    Launch(String),
    /// 经网络连接的 Hub，可以在另一台机器上。配对信息从标准输入读，角色要有 `sensor` 与 `owner`。
    Network(HostPort),
    /// 同一台机器上的 Hub，和应用一样自动登记。
    #[cfg(unix)]
    Local { socket: String, data_directory: String },
}

fn target(options: &Options) -> Result<Target, ProbeError> {
    match (options.text("hub-bin"), options.text("hub"), options.text("data-dir")) {
        (Some(binary), None, None) => Ok(Target::Launch(binary.to_owned())),
        (None, Some(address), None) => match HostPort::from_typed(address) {
            Ok(address) => Ok(Target::Network(address)),
            Err(error) => Err(ProbeError::new(format!("--hub: {error}"))),
        },
        #[cfg(unix)]
        (None, Some(socket), Some(directory)) => {
            Ok(Target::Local { socket: socket.to_owned(), data_directory: directory.to_owned() })
        }
        _ => Err(ProbeError::new("hub-check needs --hub-bin, --hub, or --hub with --data-dir")),
    }
}

/// 有没通过的检查，或没有条件检查时，是错误。
pub async fn run(options: &Options) -> Result<(), Failure> {
    let target = target(options)?;
    let mut report = Report::new(options.is_on("json"));
    check(target, &mut report).await?;
    report.finish()
}

async fn check(target: Target, report: &mut Report) -> Result<(), Failure> {
    match target {
        Target::Launch(binary) => {
            let hub = IsolatedHub::launch(&binary).await?;
            local::check(report, local_endpoint(&hub.endpoint()), &hub.data_directory()).await?;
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
        Target::Local { socket, data_directory } => {
            let endpoint = amai_node_core::hub::HubEndpoint::UnixSocket(socket.into());
            local::check(report, endpoint, data_directory.as_ref()).await
        }
    }
}

/// 有人用的实例上什么都不做。
fn refuse_in_use(other_devices: usize) -> Result<(), Failure> {
    ensure(other_devices == 0, "这个 Hub 上已经登记过设备，只对隔离的空实例运行")
}

/// 同一台机器上的 Hub。
mod local {
    use std::path::Path;
    use std::sync::Arc;

    use amai_node_core::hub::auth::{Enrollment, LocalTokenAuthenticator};
    use amai_node_core::hub::{HubClient, HubEndpoint};

    use super::node::{Node, devices};
    use super::report::{Failure, Report, ensure};

    pub async fn check(report: &mut Report, endpoint: HubEndpoint, data_directory: &Path) -> Result<(), Failure> {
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

    fn parsed(arguments: &[&str]) -> Result<Target, ProbeError> {
        target(&Options::parse(arguments.iter().map(ToString::to_string), &["json"])?)
    }

    #[test]
    fn the_hub_to_check_is_one_of_three_kinds() {
        assert!(matches!(parsed(&["--hub-bin", "amai-hub", "--json"]), Ok(Target::Launch(_))));
        let Ok(Target::Network(address)) = parsed(&["--hub", "mini.local"]) else { panic!("not a hub") };
        assert_eq!(address.to_string(), "mini.local:47800");
        #[cfg(unix)]
        assert!(matches!(parsed(&["--hub", "/tmp/h.sock", "--data-dir", "/tmp/hub"]), Ok(Target::Local { .. })));
        for unclear in [&[][..], &["--hub", "/tmp/h.sock"], &["--hub", "a", "--hub-bin", "b"], &["--data-dir", "c"]] {
            assert!(parsed(unclear).is_err(), "{unclear:?}");
        }
    }
}
