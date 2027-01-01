//! 属于 Hub、但由本机先做一部分（或代为处理）的方法（[`super::routes::Intercept`]）。

use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub;
use connectrpc::client::CallOptions;
use connectrpc::{ConnectError, ErrorCode, Response, Router, ServiceResult, handler_fn, streaming_handler_fn};
use futures::StreamExt;

use super::interface_error;
use crate::hub::mcp_tokens::McpTokens;
use crate::hub::{HubClient, Priority};
use crate::node::Started;
use crate::node::changes::ChangeFeed;
use crate::outbox::{EraseError, IngestPipeline, TimeRange};
use crate::wire;

/// 删除连带清理只以这段时间为证据的活动与记忆，数据多时要几分钟。
const ERASE_TIMEOUT: Duration = Duration::from_secs(600);

pub struct Intercepted {
    pub hub: HubClient,
    pub ingest: Started<IngestPipeline>,
    pub tokens: Arc<McpTokens>,
    pub changes: ChangeFeed,
}

/// 把方法登记成 `self` 的一个异步方法。
macro_rules! handle {
    ($self:ident, $method:ident) => {{
        let this = $self.clone();
        handler_fn(move |_, request| {
            let this = this.clone();
            async move { this.$method(request).await }
        })
    }};
}

impl Intercepted {
    pub fn register(self: Arc<Self>, router: Router) -> Router {
        let changes = self.changes.clone();
        let watch = streaming_handler_fn(move |_, request: hub::WatchChangesRequest| {
            let updates = changes.subscribe(&request.cursor);
            async move { Response::stream_ok(updates.map(|update| Ok(update.to_message()))) }
        });
        router
            .route("amai.v1.ObservationService", "EraseRange", handle!(self, erase_range))
            .route("amai.v1.PrivacyService", "SetGrant", handle!(self, set_grant))
            .route("amai.v1.PrivacyService", "RemoveGrant", handle!(self, remove_grant))
            .route_server_stream("amai.v1.StatusService", "WatchChanges", watch)
    }

    /// 先删这台设备上的（原始缓冲、内存里的画面、发件箱），再在 Hub 上删除。
    ///
    /// Hub 没有给出结论时照样报错，但删除已经记下，之后自动补做，做完之前不上传任何记录。
    async fn erase_range(&self, request: hub::EraseRangeRequest) -> ServiceResult<hub::EraseRangeResponse> {
        let from = request.from_time.as_option().and_then(wire::from_timestamp);
        let to = request.to_time.as_option().and_then(wire::from_timestamp);
        let (Some(from), Some(to)) = (from, to) else {
            return Err(ConnectError::invalid_argument("both ends of the time range are required"));
        };
        let observations = self.interactive().service(hub::ObservationServiceClient::new);
        let on_hub = async move {
            let options = CallOptions::default().with_timeout(ERASE_TIMEOUT);
            Ok(observations.erase_range_with_options(request, options).await?.into_owned())
        };
        let erased = self.ingest.get()?.erase(TimeRange::new(from, to), on_hub).await;
        Response::ok(erased.map_err(|error| match error {
            EraseError::Hub(error) => interface_error(error),
            EraseError::Stopped => ConnectError::unavailable(error.to_string()),
            EraseError::Device(_) | EraseError::Outbox(_) => ConnectError::internal(error.to_string()),
        })?)
    }

    /// 先让这个 Agent 在这台设备上有令牌，再授权（[`McpTokens::before_grant`]）。
    async fn set_grant(&self, request: hub::SetGrantRequest) -> ServiceResult<hub::SetGrantResponse> {
        self.tokens.before_grant(&request.principal).await?;
        let privacy = self.interactive().service(hub::PrivacyServiceClient::new);
        let saved = privacy.set_grant(request).await.map_err(|error| interface_error(error.into()))?;
        Response::ok(saved.into_owned())
    }

    /// 撤销之后，这个 Agent 一条授权也没有了（操作设备的另外授权，也算）就吊销它的令牌。
    async fn remove_grant(&self, request: hub::RemoveGrantRequest) -> ServiceResult<hub::RemoveGrantResponse> {
        let principal = request.principal.clone();
        let privacy = self.interactive().service(hub::PrivacyServiceClient::new);
        let removed = privacy.remove_grant(request).await.map_err(|error| interface_error(error.into()))?;
        let remaining = privacy.list_grants(hub::ListGrantsRequest::default()).await;
        let remaining = remaining.map_err(|error| interface_error(error.into()))?.into_owned();
        if !remaining.grants.iter().any(|grant| grant.principal == principal)
            && !self.may_use_devices(&principal).await?
        {
            self.tokens.revoke_all(&principal).await?;
        }
        Response::ok(removed.into_owned())
    }

    async fn may_use_devices(&self, principal: &str) -> Result<bool, ConnectError> {
        let control = self.interactive().service(hub::DeviceControlServiceClient::new);
        match control.get_device_control(hub::GetDeviceControlRequest::default()).await {
            Ok(control) => Ok(control.into_owned().grants.iter().any(|grant| grant.principal == principal)),
            // 这个 Hub 还没有设备操控。
            Err(error) if error.code == ErrorCode::Unimplemented => Ok(false),
            Err(error) => Err(interface_error(error.into())),
        }
    }

    /// 用户正等着结果。
    fn interactive(&self) -> HubClient {
        self.hub.with_priority(Priority::Interactive)
    }
}
