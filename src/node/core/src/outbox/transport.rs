//! 上传器与 Hub 之间的接口，以及经 [`HubClient`] 的实现。

use std::time::Duration;

use amai_contract::hub::{
    EraseDeviceRangeRequest, EraseRangeRequest, GetStreamStateRequest, IngestServiceClient, ObservationServiceClient,
    SubmitRequest, SubmitResponse,
};
use bytes::Bytes;
use connectrpc::ConnectError;
use connectrpc::client::CallOptions;
use futures::FutureExt;
use futures::future::BoxFuture;
use http::header::{ACCEPT, CONTENT_TYPE, HeaderName, RETRY_AFTER};
use http::{HeaderMap, HeaderValue, Method, Response, StatusCode};

use super::TimeRange;
use crate::hub::errors::{HubCallError, HubTransportError};
use crate::hub::{HubClient, HubError};
use crate::wire;

type Result<T> = std::result::Result<T, TransportError>;

/// 上传器对 Hub 的全部要求。
///
/// 每个调用都可以重发，也可以中途放弃（丢弃 future）：Hub 按批次的标识与图像的内容判重，删除可以重复执行。
pub trait IngestTransport: Send + Sync {
    /// Hub 现在收不收这台设备的记录。不收时每一条都会退回来，过后还要连同图像再发一遍，所以先不交；删除照常。
    fn takes_records(&self) -> bool {
        true
    }

    /// Hub 有没有这张已经上传、还没有被引用的图像。
    fn has_image<'a>(&'a self, sha256: &'a str, content_type: &'a str) -> BoxFuture<'a, Result<bool>>;

    fn upload_image<'a>(
        &'a self,
        sha256: &'a str,
        content_type: &'a str,
        data: Bytes,
    ) -> BoxFuture<'a, Result<ImageUpload>>;

    fn submit(&self, request: SubmitRequest) -> BoxFuture<'_, Result<SubmitResponse>>;

    /// 读一个流的状态。只要上报的角色，不要求这个流属于这台设备：`submit` 没有权限而它成功时，被拒绝的是流，不是设备。
    fn read_stream<'a>(&'a self, stream_id: &'a str) -> BoxFuture<'a, Result<()>>;

    /// 在 Hub 上删除一个时间段。
    fn erase(&self, range: TimeRange) -> BoxFuture<'_, Result<()>>;
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ImageUpload {
    Stored,
    /// Hub 不收这张图（格式不支持、解不开、太大），重传也一样。带着原因的类别。
    Refused(String),
}

/// 在 Hub 上删到哪些设备的数据（ADR-0025）。
///
/// 由使用者明确选定，不在权限不够时自动换成另一种：两者删除的范围不同，换了就不再是用户要的删除。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EraseScope {
    /// 全部设备的，要 `owner` 角色：用户在界面上删除一个时间段。
    AllDevices,
    /// 只有这台设备自己上报的，`sensor` 即可：没有界面的 Node。
    ThisDevice,
}

/// 没有得到想要的结论。
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("{error}")]
pub struct TransportError {
    pub error: HubError,
    /// Hub 建议的等待。
    pub retry_after: Option<Duration>,
}

impl From<HubError> for TransportError {
    fn from(error: HubError) -> Self {
        Self { error, retry_after: None }
    }
}

impl From<ConnectError> for TransportError {
    fn from(error: ConnectError) -> Self {
        Self { retry_after: retry_after(error.response_headers()), error: error.into() }
    }
}

fn retry_after(headers: &HeaderMap) -> Option<Duration> {
    headers.get(RETRY_AFTER)?.to_str().ok()?.trim().parse().ok().map(Duration::from_secs)
}

/// 经 [`HubClient`] 的正式实现。
pub struct HubIngestTransport {
    hub: HubClient,
    scope: EraseScope,
    upload_timeout: Duration,
}

impl HubIngestTransport {
    /// 一次几 MiB，Hub 逐条复检、写入。
    const UPLOAD_TIMEOUT: Duration = Duration::from_secs(120);

    /// 删除连带清理只以这段时间为证据的活动与记忆。
    const ERASE_TIMEOUT: Duration = Duration::from_secs(600);

    pub fn new(hub: HubClient, scope: EraseScope) -> Self {
        Self { hub, scope, upload_timeout: Self::UPLOAD_TIMEOUT }
    }

    /// 图像与记录的上传用另外的时限。
    #[must_use]
    pub fn with_upload_timeout(self, upload_timeout: Duration) -> Self {
        Self { upload_timeout, ..self }
    }

    async fn image_request(
        &self,
        method: Method,
        sha256: &str,
        (header, content_type): (HeaderName, &str),
        body: Bytes,
    ) -> Result<Response<Bytes>> {
        let content_type = HeaderValue::from_str(content_type)
            .map_err(|_| HubError::from(HubTransportError::Malformed("image content type")))?;
        let headers = HeaderMap::from_iter([(header, content_type)]);
        let path = format!("/v1/blobs/{sha256}");
        Ok(self.hub.http(method, &path, headers, body, Some(self.upload_timeout)).await?)
    }
}

impl IngestTransport for HubIngestTransport {
    fn takes_records(&self) -> bool {
        self.hub.takes_records()
    }

    fn has_image<'a>(&'a self, sha256: &'a str, content_type: &'a str) -> BoxFuture<'a, Result<bool>> {
        async move {
            let response = self.image_request(Method::HEAD, sha256, (ACCEPT, content_type), Bytes::new()).await?;
            match response.status() {
                StatusCode::OK => Ok(true),
                StatusCode::NOT_FOUND => Ok(false),
                _ => Err(failure(&response)),
            }
        }
        .boxed()
    }

    fn upload_image<'a>(
        &'a self,
        sha256: &'a str,
        content_type: &'a str,
        data: Bytes,
    ) -> BoxFuture<'a, Result<ImageUpload>> {
        async move {
            let response = self.image_request(Method::PUT, sha256, (CONTENT_TYPE, content_type), data).await?;
            Ok(match response.status() {
                StatusCode::OK | StatusCode::CREATED => ImageUpload::Stored,
                StatusCode::BAD_REQUEST
                | StatusCode::PAYLOAD_TOO_LARGE
                | StatusCode::UNSUPPORTED_MEDIA_TYPE
                | StatusCode::UNPROCESSABLE_ENTITY => {
                    let refused = HubCallError::from_http(response.status(), response.body());
                    // 请求体没有收全也是 400：再传一次就好。
                    if refused.message == "incomplete_upload" {
                        return Err(failure(&response));
                    }
                    ImageUpload::Refused(format!("http_{}", response.status().as_u16()))
                }
                _ => return Err(failure(&response)),
            })
        }
        .boxed()
    }

    fn submit(&self, request: SubmitRequest) -> BoxFuture<'_, Result<SubmitResponse>> {
        let options = CallOptions::default().with_timeout(self.upload_timeout);
        async move {
            let ingest = self.hub.service(IngestServiceClient::new);
            Ok(ingest.submit_with_options(request, options).await?.into_owned())
        }
        .boxed()
    }

    fn read_stream<'a>(&'a self, stream_id: &'a str) -> BoxFuture<'a, Result<()>> {
        async move {
            let request = GetStreamStateRequest { stream_id: stream_id.to_owned(), ..Default::default() };
            self.hub.service(IngestServiceClient::new).get_stream_state(request).await?;
            Ok(())
        }
        .boxed()
    }

    fn erase(&self, range: TimeRange) -> BoxFuture<'_, Result<()>> {
        let from_time = Some(wire::timestamp(range.start())).into();
        let to_time = Some(wire::timestamp(range.end())).into();
        let options = CallOptions::default().with_timeout(Self::ERASE_TIMEOUT);
        async move {
            match self.scope {
                EraseScope::AllDevices => {
                    let request = EraseRangeRequest { from_time, to_time, ..Default::default() };
                    let observations = self.hub.service(ObservationServiceClient::new);
                    observations.erase_range_with_options(request, options).await?;
                }
                EraseScope::ThisDevice => {
                    let request = EraseDeviceRangeRequest { from_time, to_time, ..Default::default() };
                    let ingest = self.hub.service(IngestServiceClient::new);
                    ingest.erase_device_range_with_options(request, options).await?;
                }
            }
            Ok(())
        }
        .boxed()
    }
}

fn failure(response: &Response<Bytes>) -> TransportError {
    TransportError {
        error: HubCallError::from_http(response.status(), response.body()).into(),
        retry_after: retry_after(response.headers()),
    }
}
