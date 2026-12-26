//! 对真实的 Hub 运行 `hub-check`。没有设置 `AMAI_HUB_BIN` 时跳过。

use std::io::Write;
use std::process::{Command, Output, Stdio};

#[cfg(unix)]
use amai_contract::hub::{Device, ListDevicesRequest, PairingServiceClient};
use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub};

fn hub_check(arguments: &[&str], input: &str) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_amai-node-probe"));
    command.arg("hub-check").args(arguments).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut process = command.spawn().unwrap();
    process.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
    process.wait_with_output().unwrap()
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

#[cfg(unix)]
async fn devices(hub: &IsolatedHub) -> Vec<Device> {
    let service = hub.local().service(PairingServiceClient::new);
    let listed = service.list_devices(ListDevicesRequest::default()).await.unwrap().into_owned().devices;
    listed.into_iter().filter(|device| !device.is_hub).collect()
}

#[test]
fn every_check_passes_against_isolated_hubs() {
    let Some(binary) = IsolatedHub::binary() else {
        eprintln!("skipped: {HUB_BINARY} is not set");
        return;
    };
    let output = hub_check(&["--hub-bin", binary.to_str().unwrap(), "--json"], "");
    assert_eq!(output.status.code(), Some(0), "{}{}", text(&output.stdout), text(&output.stderr));
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["failed"], 0);
    let checks = report["checks"].as_array().unwrap();
    for group in ["同机", "经网络"] {
        assert!(checks.iter().any(|check| check["group"] == group), "{group} was not checked");
    }
}

/// Hub 不归它启动、可能在另一台机器上时的用法。
#[tokio::test]
async fn a_hub_elsewhere_is_checked_with_the_pairing_information_it_printed() {
    let Some(binary) = IsolatedHub::binary() else {
        eprintln!("skipped: {HUB_BINARY} is not set");
        return;
    };
    let hub = IsolatedHub::launch(binary).await.unwrap();
    let invitation = hub.command("pair", &["--json"]).await.unwrap();
    let output = hub_check(&["--hub", &hub.address().to_string()], &invitation);
    let printed = text(&output.stdout);
    assert_eq!(output.status.code(), Some(0), "{printed}{}", text(&output.stderr));
    let code = serde_json::from_str::<serde_json::Value>(&invitation).unwrap()["pairing_code"].to_string();
    assert!(!printed.contains(code.trim_matches('"')));
}

/// 会登记、吊销设备并写入合成数据：别人在用的实例上不能运行，也不能留下能用的身份。
#[cfg(unix)]
#[tokio::test]
async fn a_hub_in_use_is_left_alone() {
    let Some(binary) = IsolatedHub::binary() else {
        eprintln!("skipped: {HUB_BINARY} is not set");
        return;
    };
    let hub = IsolatedHub::launch(binary).await.unwrap();
    let (socket, data) = (hub.socket(), hub.data_directory());
    let local = ["--hub", socket.to_str().unwrap(), "--data-dir", data.to_str().unwrap()];
    assert_eq!(hub_check(&local, "").status.code(), Some(0));
    let before = devices(&hub).await;
    assert_eq!(before.len(), 1);

    let refused = hub_check(&local, "");
    assert_eq!((refused.status.code(), text(&refused.stdout).as_str()), (Some(1), ""));
    assert!(text(&refused.stderr).contains("已经登记过设备"));
    assert_eq!(devices(&hub).await.len(), 1);

    let invitation = hub.command("pair", &["--json"]).await.unwrap();
    let refused = hub_check(&["--hub", &hub.address().to_string()], &invitation);
    assert_eq!(refused.status.code(), Some(1));
    assert!(text(&refused.stderr).contains("已经登记过设备"));
    let after = devices(&hub).await;
    let valid: Vec<_> = after.iter().filter(|device| !device.revoked_at.is_set()).map(|device| &device.id).collect();
    assert_eq!((after.len(), valid), (2, vec![&before[0].id]));
}
