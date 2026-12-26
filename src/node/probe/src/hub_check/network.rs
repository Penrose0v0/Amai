//! 经网络连接的 Hub：证书、配对、吊销；自己启动的那个还检查崩溃之后。

use std::time::Duration;

use amai_contract::hub::{
    ApprovePairingRequestRequest, ListPairingRequestsRequest, PairingServiceClient, PairingState,
};
use amai_node_core::hub::auth::{Enrollment, PairingCode};
use amai_node_core::hub::endpoint::{Fingerprint, RemoteHubAddress, seen_address};
use amai_node_core::hub::errors::HubTransportError;
use amai_node_core::hub::keys::DeviceIdentity;
use amai_node_core::hub::pairing::{PairingAttempt, PairingError};
use amai_node_core::hub::testing::{Invitation, IsolatedHub};
use amai_node_core::hub::{HubEndpoint, HubError};
use connectrpc::ErrorCode;
use tokio::sync::watch;

use super::node::{Changes, Node, STORED, description};
use super::report::{Failure, Report, ensure};

/// `process` 是自己启动的 Hub，可以杀掉它。
pub async fn check(
    report: &mut Report,
    invitation: Invitation,
    process: Option<&mut IsolatedHub>,
) -> Result<(), Failure> {
    report.group("经网络");
    let Invitation { address, code } = invitation;
    let endpoint = HubEndpoint::Remote(address.clone());
    let device = |enrollment| Node::new(endpoint.clone(), enrollment);

    report.check("证书与配对信息里的不同时拒绝连接", refuses_another_certificate(&address, &code)).await;
    // 同一个配对码：上面要是把它发了出去，这里就登记不上。
    let owner = device(Enrollment::Code(code.clone()));
    if !report.check("用一次性配对码登记并登录", signs_in(&owner)).await {
        return Ok(());
    }
    let others = owner.devices().await?.len() - 1;
    if others > 0 {
        owner.revoke(&owner.id().await?).await?;
    }
    super::refuse_in_use(others)?;

    let second = device(Enrollment::Code(code));
    report.check("用过的配对码不能再用", used_code_is_refused(&owner, &second)).await;
    let sensor = device(Enrollment::Code(owner.invite_sensor().await?));
    report.check("只有上报角色的设备能上传，不能查询，也不能看设备列表", only_reports(&sensor)).await;
    super::everyday::check(report, &owner).await;

    let mut joined = device(Enrollment::None);
    let name = "新设备请求配对：对方确认，输错一次验证码还能再试，得到自己的身份";
    if !report.check(name, joins(&owner, &mut joined, &address)).await {
        return Ok(());
    }
    let revoked = joined.identity().await?;
    let name = "上传途中吊销：上传与打开的流立即停止，身份留着，其他设备不受影响";
    report.check(name, revoked_while_uploading(&owner, &joined, &sensor)).await;
    report.check("重新配对得到新的身份，原来的连接接着能用", joins_again(&owner, &mut joined, &address)).await;

    if let Some(process) = process {
        let name = "Hub 在上传途中崩溃三次：用原来的身份接着传，不多不少";
        report.check(name, survives_crashes(process, &owner, &sensor)).await;
        let returning = device(Enrollment::None);
        report.check("Hub 重新启动之后，吊销过的身份仍然被拒绝", is_still_refused(returning, &revoked)).await;
    }
    super::everyday::check_storage(report, &owner).await;
    Ok(())
}

async fn refuses_another_certificate(address: &RemoteHubAddress, code: &PairingCode) -> Result<(), Failure> {
    let elsewhere = RemoteHubAddress { fingerprint: Fingerprint::of(b"another certificate"), ..address.clone() };
    let node = Node::new(HubEndpoint::Remote(elsewhere), Enrollment::Code(code.clone()));
    let error = node.statistics().await.err();
    ensure(error == Some(HubTransportError::IdentityMismatch.into()), format!("{error:?}"))
}

async fn signs_in(node: &Node) -> Result<(), Failure> {
    node.statistics().await?;
    Ok(())
}

async fn used_code_is_refused(owner: &Node, second: &Node) -> Result<(), Failure> {
    let error = second.statistics().await.err();
    ensure(error.as_ref().and_then(HubError::code) == Some(ErrorCode::PermissionDenied), format!("{error:?}"))?;
    let devices = owner.devices().await?.len();
    ensure(devices == 1, format!("登记了 {devices} 台设备"))
}

async fn only_reports(sensor: &Node) -> Result<(), Failure> {
    sensor.submit("upload", 1..=1).await?.all_are(STORED)?;
    for error in [sensor.statistics().await.err(), sensor.devices().await.err()] {
        let code = error.as_ref().and_then(HubError::code);
        let refused = matches!(code, Some(ErrorCode::PermissionDenied | ErrorCode::Unauthenticated));
        ensure(refused, format!("{error:?}"))?;
    }
    Ok(())
}

async fn joins(owner: &Node, joined: &mut Node, address: &RemoteHubAddress) -> Result<(), Failure> {
    joined.adopt(&pair(owner, address).await?).await?;
    ensure(joined.id().await? != owner.id().await?, "两台设备的身份相同")?;
    signs_in(joined).await
}

/// 从新设备发起的配对，由 `owner` 确认。先输错一次验证码。
async fn pair(owner: &Node, address: &RemoteHubAddress) -> Result<DeviceIdentity, Failure> {
    let seen = seen_address(address.address.clone(), Duration::from_secs(10)).await?;
    ensure(seen == *address, "看到的证书与配对信息里的不同")?;
    let attempt = PairingAttempt::request(seen, &description()).await?;
    let service = owner.hub.service(PairingServiceClient::new);
    let requests = service.list_pairing_requests(ListPairingRequestsRequest::default()).await?.into_owned().requests;
    let pending = requests.into_iter().find(|request| request.state == PairingState::PAIRING_STATE_PENDING);
    let request_id = pending.ok_or("对方没有看到配对请求")?.request_id;
    let approval = ApprovePairingRequestRequest { request_id, ..Default::default() };
    let code = service.approve_pairing_request(approval).await?.into_owned().code;
    let wrong = attempt.complete(PairingCode::new("0000-0000")).await;
    ensure(wrong == Err(PairingError::WrongCode { attempts_left: 2 }), format!("{wrong:?}"))?;
    Ok(attempt.complete(PairingCode::new(code)).await?)
}

/// 一批一批地上传，直到 Hub 说这台设备不再有效。
async fn revoked_while_uploading(owner: &Node, lost: &Node, other: &Node) -> Result<(), Failure> {
    let id = lost.id().await?;
    let before = owner.saved().await?.0;
    let mut changes = lost.watch().await?;
    let (uploaded, mut progress) = watch::channel(0_i64);
    let upload = async {
        loop {
            let next = *uploaded.borrow() + 1;
            match lost.submit("upload", next..=next).await {
                Ok(reply) => reply.all_are(STORED)?,
                Err(error) => return Ok(error),
            }
            uploaded.send_replace(next);
        }
    };
    let revoke = async {
        progress.wait_for(|uploaded| *uploaded >= 10).await?;
        Ok::<_, Failure>(owner.revoke(&id).await?)
    };
    let (stopped, ()) = tokio::try_join!(upload, revoke)?;
    // 吊销时已经通过认证、正要写入的那一次由存储层拒绝，错误码不同；之后的每一次都说要重新配对。
    let refused = matches!(stopped.code(), Some(ErrorCode::Unauthenticated | ErrorCode::PermissionDenied));
    ensure(refused, format!("上传停在 {stopped:?}"))?;
    let next = *uploaded.borrow() + 1;
    let again = lost.submit("upload", next..=next).await.err();
    ensure(again.as_ref().is_some_and(HubError::needs_pairing), format!("再次上传得到 {again:?}"))?;
    let ended = end(&mut changes).await;
    ensure(ended.as_ref().is_some_and(HubError::needs_pairing), format!("流停在 {ended:?}"))?;

    ensure(lost.id().await? == id, "身份换了")?;
    // 吊销的那一刻正在处理的一批可能已经保存，只是没有收到答复。
    let uploaded = *uploaded.borrow();
    let saved = i64::from(owner.saved().await?.0 - before);
    ensure(saved == uploaded || saved == uploaded + 1, format!("上传了 {uploaded} 批，保存了 {saved} 批"))?;
    other.submit("upload", 2..=2).await?.all_are(STORED)
}

/// 读到流因为错误结束为止；正常结束时是 `None`。
async fn end(changes: &mut Changes) -> Option<HubError> {
    loop {
        match changes.message().await {
            // 吊销之前写入的通知可能还在路上。
            Ok(Some(_)) => {}
            Ok(None) => return None,
            Err(error) => return Some(error.into()),
        }
    }
}

async fn joins_again(owner: &Node, joined: &mut Node, address: &RemoteHubAddress) -> Result<(), Failure> {
    let before = joined.id().await?;
    joined.adopt(&pair(owner, address).await?).await?;
    ensure(joined.id().await? != before, "还是原来的身份")?;
    joined.submit("upload", 1..=5).await?.all_are(STORED)
}

async fn survives_crashes(process: &mut IsolatedHub, owner: &Node, node: &Node) -> Result<(), Failure> {
    const FIRST: i64 = 3;
    const LAST: i64 = 62;
    let before = owner.saved().await?.0;
    let id = node.id().await?;
    let (uploaded, mut progress) = watch::channel(FIRST - 1);
    let upload = async {
        let mut failures = 0;
        while *uploaded.borrow() < LAST {
            let next = *uploaded.borrow() + 1;
            match node.submit("upload", next..=next).await {
                // 崩溃之前已经保存、只是没有收到答复的，重发时判为重复。
                Ok(_) => _ = uploaded.send_replace(next),
                Err(error) if error.is_transient() => {
                    failures += 1;
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
                Err(error) => return Err(Failure::from(error)),
            }
        }
        Ok(failures)
    };
    let crash = async {
        for reached in [15, 30, 45] {
            progress.wait_for(|uploaded| *uploaded >= reached).await?;
            process.kill();
            process.start().await?;
        }
        Ok(())
    };
    let (failures, ()) = tokio::try_join!(upload, crash)?;
    ensure(failures > 0, "崩溃没有打断上传，没有检查到要检查的")?;
    let (sent, saved) = (LAST - FIRST + 1, i64::from(owner.saved().await?.0 - before));
    ensure(saved == sent, format!("上传了 {sent} 批，保存了 {saved} 批"))?;
    ensure(node.id().await? == id, "身份换了")
}

async fn is_still_refused(mut node: Node, revoked: &DeviceIdentity) -> Result<(), Failure> {
    node.adopt(revoked).await?;
    let error = node.statistics().await.err();
    ensure(error.as_ref().is_some_and(HubError::needs_pairing), format!("{error:?}"))
}
