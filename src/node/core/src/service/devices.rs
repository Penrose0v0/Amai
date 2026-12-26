//! `amai.node.v1.DeviceService`：这台设备用哪一个 Hub，以及它自己是 Hub 时接不接受其他设备。

use std::sync::Arc;
use std::time::Duration;

use amai_contract::node as pb;
use amai_contract::node::DeviceService;
use connectrpc::{ConnectError, RequestContext, Response, ServiceRequest, ServiceResult, ServiceStream};
use futures::StreamExt;
use tokio_stream::wrappers::WatchStream;

use crate::hub::auth::PairingCode;
use crate::hub::mcp_tokens::McpTokens;
use crate::hub::pairing::{HubJoin, PairingRequestWatcher};
use crate::hub::ready_sync::ReadySync;
use crate::hub::ready_sync::network_access::NetworkAccess;
use crate::hub::remote::{ChangeAddressError, RemoteHubSettings};
use crate::node::Started;
use crate::node::shell::Shell;
use crate::outbox::{IngestPipeline, OutboxError, SetAsideOutbox};
use crate::wire;

/// 改了网络设置之后等 Hub 照做的时间。Hub 正在重新启动时来不及，界面先显示还没有结果的样子。
const NETWORK_LIMIT: Duration = Duration::from_secs(5);

pub struct DevicesApi {
    pub join: HubJoin,
    pub remote: RemoteHubSettings,
    /// 这台设备管理着自己的 Hub 时才有。
    pub network: Option<Arc<NetworkAccess>>,
    pub ready: Arc<ReadySync>,
    pub requests: Arc<PairingRequestWatcher>,
    pub tokens: Arc<McpTokens>,
    pub ingest: Started<IngestPipeline>,
    pub shell: Arc<dyn Shell>,
}

fn not_saved(error: impl std::error::Error) -> ConnectError {
    tracing::error!(%error, "a device setting was not saved");
    ConnectError::internal(error.to_string())
}

fn records_message(outbox: SetAsideOutbox) -> pb::SetAsideRecords {
    pb::SetAsideRecords {
        id: outbox.id,
        count: outbox.records.try_into().unwrap_or(i64::MAX),
        oldest_time: outbox.oldest.map(wire::timestamp).into(),
        newest_time: outbox.newest.map(wire::timestamp).into(),
        same_hub: outbox.is_same_hub,
        bytes: outbox.bytes.try_into().unwrap_or(i64::MAX),
        ..Default::default()
    }
}

fn outbox_failed(error: OutboxError) -> ConnectError {
    ConnectError::internal(error.to_string())
}

#[expect(refining_impl_trait, reason = "返回具体的消息类型，调用方只有生成的路由")]
impl DeviceService for DevicesApi {
    async fn get_network_access(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::GetNetworkAccessRequest>,
    ) -> ServiceResult<pb::GetNetworkAccessResponse> {
        // 没有自己的 Hub 时是缺省值：`manages_hub` 为 false。
        let access = self.network.as_ref().map(|network| network.current()).unwrap_or_default();
        Response::ok(pb::GetNetworkAccessResponse { access: Some(access).into(), ..Default::default() })
    }

    async fn set_network_access(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SetNetworkAccessRequest>,
    ) -> ServiceResult<pb::SetNetworkAccessResponse> {
        let Some(network) = &self.network else {
            return Err(ConnectError::failed_precondition("this device does not manage a hub"));
        };
        network.set(request.enabled, request.host).map_err(not_saved)?;
        self.ready.rerun(NetworkAccess::STEP);
        let access = network.settled(NETWORK_LIMIT).await;
        Response::ok(pb::SetNetworkAccessResponse { access: Some(access).into(), ..Default::default() })
    }

    async fn dismiss_pairing_request(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::DismissPairingRequestRequest>,
    ) -> ServiceResult<pb::DismissPairingRequestResponse> {
        self.requests.dismiss(request.request_id);
        Response::ok(pb::DismissPairingRequestResponse::default())
    }

    async fn locate_agent(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::LocateAgentRequest>,
    ) -> ServiceResult<pb::LocateAgentResponse> {
        let on_another_device = self.tokens.is_on_another_device(request.principal).await?;
        Response::ok(pb::LocateAgentResponse { on_another_device, ..Default::default() })
    }

    // MARK: 连接到另一台设备上的 Hub

    async fn watch_join(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchJoinRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchJoinResponse>> {
        let states = WatchStream::new(self.join.subscribe());
        Response::stream_ok(
            states.map(|state| Ok(pb::WatchJoinResponse { state: Some(state).into(), ..Default::default() })),
        )
    }

    /// 已经在进行时不重新开始：界面从 `WatchJoin` 看到现在的步骤。
    async fn start_join(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::StartJoinRequest>,
    ) -> ServiceResult<pb::StartJoinResponse> {
        self.join.start(request.address);
        Response::ok(pb::StartJoinResponse::default())
    }

    async fn submit_join_code(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SubmitJoinCodeRequest>,
    ) -> ServiceResult<pb::SubmitJoinCodeResponse> {
        self.join.submit_code(PairingCode::new(request.code));
        Response::ok(pb::SubmitJoinCodeResponse::default())
    }

    async fn cancel_join(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::CancelJoinRequest>,
    ) -> ServiceResult<pb::CancelJoinResponse> {
        self.join.cancel();
        Response::ok(pb::CancelJoinResponse::default())
    }

    async fn switch_hub(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SwitchHubRequest>,
    ) -> ServiceResult<pb::SwitchHubResponse> {
        if request.remote && self.remote.known().is_none() {
            return Err(ConnectError::failed_precondition("no remote hub is known"));
        }
        self.remote.set_in_use(request.remote).map_err(not_saved)?;
        self.shell.relaunch();
        Response::ok(pb::SwitchHubResponse::default())
    }

    async fn change_hub_address(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::ChangeHubAddressRequest>,
    ) -> ServiceResult<pb::ChangeHubAddressResponse> {
        use pb::ChangeHubAddressError as Reason;
        let error = match self.remote.change_address(request.address).await {
            Ok(_) => {
                self.shell.relaunch();
                Reason::Unspecified
            }
            Err(ChangeAddressError::InvalidAddress) => Reason::InvalidAddress,
            Err(ChangeAddressError::Unreachable) => Reason::Unreachable,
            Err(ChangeAddressError::DifferentHub) => Reason::DifferentHub,
            Err(ChangeAddressError::NoRemoteHub) => {
                return Err(ConnectError::failed_precondition("no remote hub is in use"));
            }
            Err(ChangeAddressError::NotSaved(error)) => return Err(not_saved(error)),
        };
        Response::ok(pb::ChangeHubAddressResponse { error: error.into(), ..Default::default() })
    }

    // MARK: 换 Hub 时还没有交出的记录

    async fn list_set_aside_records(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ListSetAsideRecordsRequest>,
    ) -> ServiceResult<pb::ListSetAsideRecordsResponse> {
        let found = self.ingest.get()?.set_aside().await.map_err(outbox_failed)?;
        let items = found.into_iter().map(records_message).collect();
        Response::ok(pb::ListSetAsideRecordsResponse { items, ..Default::default() })
    }

    async fn recover_set_aside_records(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::RecoverSetAsideRecordsRequest>,
    ) -> ServiceResult<pb::RecoverSetAsideRecordsResponse> {
        let recovered = self.ingest.get()?.recover(request.id.to_owned()).await;
        Response::ok(pb::RecoverSetAsideRecordsResponse {
            recovered: recovered.records.try_into().unwrap_or(i64::MAX),
            complete: recovered.is_complete,
            ..Default::default()
        })
    }

    async fn discard_set_aside_records(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::DiscardSetAsideRecordsRequest>,
    ) -> ServiceResult<pb::DiscardSetAsideRecordsResponse> {
        self.ingest.get()?.discard(request.id.to_owned()).await.map_err(outbox_failed)?;
        Response::ok(pb::DiscardSetAsideRecordsResponse::default())
    }
}
