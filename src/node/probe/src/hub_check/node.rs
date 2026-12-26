//! 检查里的一台设备。

use std::ops::RangeInclusive;
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};

use amai_contract::hub::record_result::Disposition;
use amai_contract::hub::{
    Device, GetStatisticsRequest, GetStatisticsResponse, IngestServiceClient, ListDevicesRequest, PairingServiceClient,
    PrivacyServiceClient, RevokeDeviceRequest, StatusServiceClient, StreamRecord, SubmitRequest, WatchChangesRequest,
    WatchChangesResponseView, stream_record,
};
use amai_node_core::clock::SystemClock;
use amai_node_core::hub::auth::{DeviceDescription, DeviceKeyAuthenticator, Enrollment, PairingCode};
use amai_node_core::hub::errors::HubCallError;
use amai_node_core::hub::keys::{DeviceIdentity, DeviceKeyStore};
use amai_node_core::hub::testing::{MemorySecrets, synthetic_batch};
use amai_node_core::hub::{HubBody, HubClient, HubEndpoint, HubError};
use bytes::Bytes;
use connectrpc::client::ServerStream;
use http::{HeaderMap, HeaderValue, Method, StatusCode, header};

use super::report::{Failure, ensure};

pub const STORED: Disposition = Disposition::DISPOSITION_STORED;
pub const DUPLICATE: Disposition = Disposition::DISPOSITION_DUPLICATE;

pub const PLATFORM: &str = if cfg!(windows) { "windows" } else { "macos" };

pub type Changes = ServerStream<HubBody, WatchChangesResponseView<'static>>;

/// 自己的身份与到 Hub 的连接。身份只在内存里，随进程一起消失。
pub struct Node {
    pub hub: HubClient,
    keys: DeviceKeyStore,
    /// 批次与流的标识在一个 Hub 上不能重复，每台设备用自己的编号生成。
    number: u32,
}

impl Node {
    pub fn new(endpoint: HubEndpoint, enrollment: Enrollment) -> Self {
        let keys = DeviceKeyStore::new(Arc::new(MemorySecrets::default()), "amai-node-probe", "hub-check");
        let authenticator = DeviceKeyAuthenticator::new(keys.clone(), enrollment, description(), Arc::new(SystemClock));
        Self { hub: HubClient::new(endpoint, Arc::new(authenticator)), keys, number: next_number() }
    }

    pub async fn identity(&self) -> Result<DeviceIdentity, Failure> {
        Ok(self.keys.load().await?.ok_or("没有保存设备的身份")?)
    }

    pub async fn id(&self) -> Result<String, Failure> {
        Ok(self.identity().await?.device_id)
    }

    /// 换成配对得到的身份。对 Hub 来说这是另一台设备，批次与流也从头编号。
    pub async fn adopt(&mut self, identity: &DeviceIdentity) -> Result<(), Failure> {
        self.number = next_number();
        Ok(self.keys.save(identity).await?)
    }

    pub async fn devices(&self) -> Result<Vec<Device>, HubError> {
        devices(&self.hub).await
    }

    pub async fn revoke(&self, device_id: &str) -> Result<(), HubError> {
        let request = RevokeDeviceRequest { device_id: device_id.into(), ..Default::default() };
        self.hub.service(PairingServiceClient::new).revoke_device(request).await?;
        Ok(())
    }

    /// 签发一个一次性配对码，用它登记的设备只能上报。
    pub async fn invite_sensor(&self) -> Result<PairingCode, Failure> {
        #[derive(serde::Deserialize)]
        struct Issued {
            pairing_code: String,
        }
        let headers = HeaderMap::from_iter([(header::CONTENT_TYPE, HeaderValue::from_static("application/json"))]);
        let body = Bytes::from_static(br#"{"roles":["sensor"]}"#);
        let reply = self.hub.http(Method::POST, "/v1/admin/pairing-codes", headers, body, None).await?;
        if !reply.status().is_success() {
            return Err(HubCallError::from_http(reply.status(), reply.body()).into());
        }
        Ok(PairingCode::new(serde_json::from_slice::<Issued>(reply.body())?.pairing_code))
    }

    pub async fn get(&self, path: &str) -> Result<(StatusCode, Bytes), HubError> {
        let reply = self.hub.http(Method::GET, path, HeaderMap::new(), Bytes::new(), None).await?;
        Ok((reply.status(), reply.into_body()))
    }

    pub async fn statistics(&self) -> Result<GetStatisticsResponse, HubError> {
        let service = self.hub.service(PrivacyServiceClient::new);
        Ok(service.get_statistics(GetStatisticsRequest::default()).await?.into_owned())
    }

    /// Hub 保存了多少：批次、感知数据、内容、内容块。
    pub async fn saved(&self) -> Result<(i32, i32, i32, i32), HubError> {
        let saved = self.statistics().await?;
        Ok((saved.captures, saved.observations, saved.contents, saved.blocks))
    }

    /// 上传这几批合成数据。一个流里的编号要从 1 开始、连着往下。
    pub async fn submit(&self, stream: &str, batches: RangeInclusive<i64>) -> Result<Submitted, HubError> {
        let (sent, last) = (batches.clone().count(), *batches.end());
        let records = batches.map(|seq| StreamRecord {
            seq,
            body: Some(stream_record::Body::Batch(Box::new(synthetic_batch(self.number, seq)))),
            ..Default::default()
        });
        let stream_id = format!("probe-{}-{stream}", self.number);
        let request = SubmitRequest { stream_id, records: records.collect(), ..Default::default() };
        let reply = self.hub.service(IngestServiceClient::new).submit(request).await?.into_owned();
        let results = reply.results.iter().map(|result| result.disposition.as_known().unwrap_or_default()).collect();
        Ok(Submitted { sent, results, confirmed: reply.contiguous_ack >= last })
    }

    /// 打开变更流，读到它的第一条：Hub 一打开就发。
    pub async fn watch(&self) -> Result<Changes, Failure> {
        let service = self.hub.service(StatusServiceClient::new);
        let mut changes = service.watch_changes(WatchChangesRequest::default()).await.map_err(HubError::from)?;
        changes.message().await?.ok_or("流自己结束了")?;
        Ok(changes)
    }
}

fn next_number() -> u32 {
    static NEXT: AtomicU32 = AtomicU32::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

/// Hub 对一次上传的答复。
pub struct Submitted {
    sent: usize,
    results: Vec<Disposition>,
    /// 确认的水位到了最后一批：发件箱据此删除本机的副本。
    confirmed: bool,
}

impl Submitted {
    /// 每一批都是这个结论，而且都确认了。
    pub fn all_are(self, expected: Disposition) -> Result<(), Failure> {
        let Self { sent, results, confirmed } = self;
        ensure(results == vec![expected; sent], format!("上传了 {sent} 批，答复是 {results:?}"))?;
        ensure(confirmed, "有结论，但确认的水位没有跟上")
    }
}

/// 名称不用这台机器的：它会留在 Hub 上，也可能出现在贴出来的结果里。
pub fn description() -> DeviceDescription {
    DeviceDescription { name: "amai-node-probe".into(), platform: PLATFORM }
}

/// 登记过的设备（含已吊销的），不含 Hub 本机的管理身份。
pub async fn devices(hub: &HubClient) -> Result<Vec<Device>, HubError> {
    let reply = hub.service(PairingServiceClient::new).list_devices(ListDevicesRequest::default()).await?;
    Ok(reply.into_owned().devices.into_iter().filter(|device| !device.is_hub).collect())
}
