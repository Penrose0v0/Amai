//! `amai.node.v1.AgentService`：助手用哪一个 Amai Agent。

use std::sync::Arc;
use std::time::Duration;

use amai_contract::node as pb;
use amai_contract::node::AgentService;
use connectrpc::{ConnectError, RequestContext, Response, ServiceRequest, ServiceResult, ServiceStream};
use futures::StreamExt;

use super::interface_error;
use crate::hub::auth::PairingCode;
use crate::node::agent::ChosenAgent;
use crate::node::agent_access::{AgentAccess, MemoryCeilings};
use crate::node::updates::{distinct, updates};

/// 对话里每来一段文字也会通知一次，这里只关心 Agent 本身。
const INTERVAL: Duration = Duration::from_millis(200);

pub struct AgentApi {
    pub chosen: Arc<ChosenAgent>,
    pub access: Arc<AgentAccess>,
}

impl AgentApi {
    fn state(&self) -> impl Fn() -> pb::AgentState + Send + use<> {
        let (chosen, access) = (self.chosen.clone(), self.access.clone());
        move || pb::AgentState { memory: Some(access.message()).into(), ..chosen.state() }
    }
}

#[expect(refining_impl_trait, reason = "返回具体的消息类型，调用方只有生成的路由")]
impl AgentService for AgentApi {
    async fn watch_agent(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchAgentRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchAgentResponse>> {
        let versions = [self.chosen.agent().subscribe(), self.chosen.subscribe(), self.access.subscribe()];
        let states = updates(versions, INTERVAL, distinct(self.state()));
        Response::stream_ok(
            states.map(|state| Ok(pb::WatchAgentResponse { state: Some(state).into(), ..Default::default() })),
        )
    }

    async fn install_agent(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::InstallAgentRequest>,
    ) -> ServiceResult<pb::InstallAgentResponse> {
        self.chosen.install().await;
        Response::ok(pb::InstallAgentResponse::default())
    }

    async fn set_agent_enabled(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SetAgentEnabledRequest>,
    ) -> ServiceResult<pb::SetAgentEnabledResponse> {
        self.chosen.set_enabled(request.enabled).await;
        Response::ok(pb::SetAgentEnabledResponse::default())
    }

    async fn forget_agent(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ForgetAgentRequest>,
    ) -> ServiceResult<pb::ForgetAgentResponse> {
        self.access.forget_agent().await;
        Response::ok(pb::ForgetAgentResponse::default())
    }

    async fn retry_agent(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::RetryAgentRequest>,
    ) -> ServiceResult<pb::RetryAgentResponse> {
        self.chosen.agent().retry_now();
        Response::ok(pb::RetryAgentResponse::default())
    }

    // MARK: 配对

    async fn begin_agent_pairing(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::BeginAgentPairingRequest>,
    ) -> ServiceResult<pb::BeginAgentPairingResponse> {
        self.chosen.begin_pairing();
        Response::ok(pb::BeginAgentPairingResponse::default())
    }

    async fn request_agent_pairing(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::RequestAgentPairingRequest>,
    ) -> ServiceResult<pb::RequestAgentPairingResponse> {
        self.chosen.request_pairing(request.address).await;
        Response::ok(pb::RequestAgentPairingResponse::default())
    }

    async fn submit_agent_pairing_code(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SubmitAgentPairingCodeRequest>,
    ) -> ServiceResult<pb::SubmitAgentPairingCodeResponse> {
        self.chosen.submit_pairing_code(PairingCode::new(request.code)).await;
        Response::ok(pb::SubmitAgentPairingCodeResponse::default())
    }

    async fn cancel_agent_pairing(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::CancelAgentPairingRequest>,
    ) -> ServiceResult<pb::CancelAgentPairingResponse> {
        self.chosen.cancel_pairing();
        Response::ok(pb::CancelAgentPairingResponse::default())
    }

    // MARK: 它那台机器上的设置

    async fn change_agent_settings(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::ChangeAgentSettingsRequest>,
    ) -> ServiceResult<pb::ChangeAgentSettingsResponse> {
        let change = request.to_owned_message().change.into_option();
        let change = change.ok_or_else(|| ConnectError::invalid_argument("a change is required"))?;
        let problem = self.chosen.change_settings(change).await.err().into();
        Response::ok(pb::ChangeAgentSettingsResponse { problem, ..Default::default() })
    }

    async fn set_up_backend(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SetUpBackendRequest>,
    ) -> ServiceResult<pb::SetUpBackendResponse> {
        if !self.chosen.set_up_backend(request.backend) {
            return Err(ConnectError::failed_precondition("another setup is in progress, or no agent is in use"));
        }
        Response::ok(pb::SetUpBackendResponse::default())
    }

    async fn submit_backend_code(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SubmitBackendCodeRequest>,
    ) -> ServiceResult<pb::SubmitBackendCodeResponse> {
        if !self.chosen.submit_backend_code(request.code) {
            return Err(ConnectError::failed_precondition("no setup is waiting for a code"));
        }
        Response::ok(pb::SubmitBackendCodeResponse::default())
    }

    async fn cancel_backend_setup(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::CancelBackendSetupRequest>,
    ) -> ServiceResult<pb::CancelBackendSetupResponse> {
        self.chosen.cancel_backend_setup();
        Response::ok(pb::CancelBackendSetupResponse::default())
    }

    // MARK: 个人记忆

    async fn get_memory_access(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::GetMemoryAccessRequest>,
    ) -> ServiceResult<pb::GetMemoryAccessResponse> {
        let (ceilings, suggestion) = self.access.ceilings().await.map_err(interface_error)?;
        Response::ok(pb::GetMemoryAccessResponse {
            ceilings: ceilings.messages(),
            suggestion: suggestion.messages(),
            ..Default::default()
        })
    }

    async fn apply_memory_access(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::ApplyMemoryAccessRequest>,
    ) -> ServiceResult<pb::ApplyMemoryAccessResponse> {
        let ceilings = MemoryCeilings::from_messages(&request.to_owned_message().ceilings);
        let problem = self.access.apply(ceilings).await.err().into();
        Response::ok(pb::ApplyMemoryAccessResponse { problem, ..Default::default() })
    }

    async fn reconnect_memory(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ReconnectMemoryRequest>,
    ) -> ServiceResult<pb::ReconnectMemoryResponse> {
        let problem = self.access.reconnect().await.err().into();
        Response::ok(pb::ReconnectMemoryResponse { problem, ..Default::default() })
    }
}
