//! 有全部角色的设备平时做的事。同机与经网络都一样。

use amai_contract::hub::{
    GetSettingsRequest, GetStatusRequest, ObservationServiceClient, SearchObservationsRequest, SettingsServiceClient,
    StatusServiceClient,
};
use amai_node_core::hub::client::ClientInfo;
use bytes::Bytes;
use http::{Request, StatusCode, header};
use http_body_util::BodyExt;

use super::node::{DUPLICATE, Node, PLATFORM, STORED};
use super::report::{Failure, Report, ensure};

pub async fn check(report: &mut Report, node: &Node) {
    report.check("握手，双方都接受对方的协议版本", handshakes(node)).await;
    report.check("只读的调用与普通端点", reads(node)).await;
    report.check("上传；在原来的流上重放、换一个流重放，都判为重复，数据不变", uploads_once(node)).await;
    report.check("变更流：写入之后有通知，放弃的流不占位置", watches(node)).await;
    report.check("同时发出 32 个请求，都成功", calls_at_once(node)).await;
    report.check("原样转发界面的请求：单次调用与流", forwards(node)).await;
}

/// 其他检查都做完之后再看。
pub async fn check_storage(report: &mut Report, node: &Node) {
    report.check("Hub 的存储完整", is_intact(node)).await;
}

async fn handshakes(node: &Node) -> Result<(), Failure> {
    let info = ClientInfo { version: env!("CARGO_PKG_VERSION").into(), platform: PLATFORM };
    let handshake = node.hub.hello(&info).await?;
    ensure(handshake.is_compatible(), format!("{handshake:?}"))
}

async fn reads(node: &Node) -> Result<(), Failure> {
    let status = node.hub.service(StatusServiceClient::new).get_status(GetStatusRequest::default()).await?;
    ensure(status.into_owned().host_time.is_set(), "状态里没有 Hub 的时间")?;
    let settings = node.hub.service(SettingsServiceClient::new).get_settings(GetSettingsRequest::default()).await?;
    ensure(settings.into_owned().settings.is_set(), "没有设置")?;
    let search = SearchObservationsRequest { keywords: "没有写过的文字".into(), ..Default::default() };
    let found = node.hub.service(ObservationServiceClient::new).search_observations(search).await?;
    ensure(found.into_owned().hits.is_empty(), "搜到了没有写过的内容")?;
    let id = node.id().await?;
    let devices = node.devices().await?;
    ensure(devices.iter().any(|device| device.is_caller && device.id == id), "设备列表里认不出自己")?;
    let (settings, _) = node.get("/v1/admin/host-settings").await?;
    let (image, _) = node.get("/v1/observations/none/image").await?;
    ensure((settings, image) == (StatusCode::OK, StatusCode::NOT_FOUND), format!("{settings}, {image}"))
}

async fn uploads_once(node: &Node) -> Result<(), Failure> {
    let before = node.saved().await?;
    node.submit("upload", 1..=20).await?.all_are(STORED)?;
    let after = node.saved().await?;
    ensure((after.0, after.1) == (before.0 + 20, before.1 + 20), format!("{before:?} → {after:?}"))?;
    for stream in ["upload", "replay"] {
        node.submit(stream, 1..=20).await?.all_are(DUPLICATE)?;
    }
    let replayed = node.saved().await?;
    ensure(replayed == after, format!("{after:?} → {replayed:?}"))
}

async fn watches(node: &Node) -> Result<(), Failure> {
    let mut changes = node.watch().await?;
    node.submit("upload", 21..=21).await?.all_are(STORED)?;
    let change = changes.message().await?.ok_or("流自己结束了")?.to_owned_message();
    ensure(!change.changes.is_empty(), "通知里没有变更")?;
    drop(changes);
    // Hub 同时只处理一台设备的四个请求：断不开的话，几次之后就没有位置了。
    for _ in 0..12 {
        drop(node.watch().await?);
    }
    node.statistics().await?;
    Ok(())
}

async fn calls_at_once(node: &Node) -> Result<(), Failure> {
    futures::future::try_join_all((0..32).map(|_| node.statistics())).await?;
    Ok(())
}

/// 界面用 JSON 编码的 Connect 协议，Node 不解码。
async fn forwards(node: &Node) -> Result<(), Failure> {
    let request = |method: &str, content_type: &str, body: &'static [u8]| {
        Request::post(format!("/amai.v1.StatusService/{method}"))
            .header(header::CONTENT_TYPE, content_type)
            .header("connect-protocol-version", "1")
            .body(Bytes::from_static(body))
    };
    let reply = node.hub.forward(request("GetStatus", "application/json", b"{}")?).await?;
    ensure(reply.status() == StatusCode::OK, reply.status().to_string())?;
    let status: serde_json::Value = serde_json::from_slice(&reply.into_body().collect().await?.to_bytes())?;
    ensure(status["hostTime"].is_string(), "状态里没有 Hub 的时间")?;

    // 流里的每条消息前面是一个字节的标志与四个字节的长度。
    let reply = node.hub.forward(request("WatchChanges", "application/connect+json", b"\0\0\0\0\x02{}")?).await?;
    let first = reply.into_body().frame().await.ok_or("流里什么都没有")??.into_data().unwrap_or_default();
    ensure(first.first() == Some(&0) && first.get(5) == Some(&b'{'), "流的第一条不是 JSON 消息")
}

async fn is_intact(node: &Node) -> Result<(), Failure> {
    let (_, status) = node.get("/v1/admin/status").await?;
    let status: serde_json::Value = serde_json::from_slice(&status)?;
    let problems = &status["integrity_problems"];
    ensure(problems.as_array().is_some_and(Vec::is_empty), problems.to_string())
}
