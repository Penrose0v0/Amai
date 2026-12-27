//! `amai.node.v1.AgentService`：助手用哪一个 Amai Agent。

use amai_contract::node as pb;
use amai_contract::node::AgentService;
use connectrpc::{ConnectError, RequestContext, ServiceRequest, ServiceResult, ServiceStream};

pub struct AgentApi;

#[expect(refining_impl_trait, reason = "返回具体的消息类型，调用方只有生成的路由")]
impl AgentService for AgentApi {
    async fn watch_agent(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchAgentRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchAgentResponse>> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn install_agent(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::InstallAgentRequest>,
    ) -> ServiceResult<pb::InstallAgentResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn set_agent_enabled(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::SetAgentEnabledRequest>,
    ) -> ServiceResult<pb::SetAgentEnabledResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn forget_agent(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ForgetAgentRequest>,
    ) -> ServiceResult<pb::ForgetAgentResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn retry_agent(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::RetryAgentRequest>,
    ) -> ServiceResult<pb::RetryAgentResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn begin_agent_pairing(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::BeginAgentPairingRequest>,
    ) -> ServiceResult<pb::BeginAgentPairingResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn request_agent_pairing(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::RequestAgentPairingRequest>,
    ) -> ServiceResult<pb::RequestAgentPairingResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn submit_agent_pairing_code(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::SubmitAgentPairingCodeRequest>,
    ) -> ServiceResult<pb::SubmitAgentPairingCodeResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn cancel_agent_pairing(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::CancelAgentPairingRequest>,
    ) -> ServiceResult<pb::CancelAgentPairingResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn change_agent_settings(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ChangeAgentSettingsRequest>,
    ) -> ServiceResult<pb::ChangeAgentSettingsResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn set_up_backend(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::SetUpBackendRequest>,
    ) -> ServiceResult<pb::SetUpBackendResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn submit_backend_code(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::SubmitBackendCodeRequest>,
    ) -> ServiceResult<pb::SubmitBackendCodeResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn cancel_backend_setup(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::CancelBackendSetupRequest>,
    ) -> ServiceResult<pb::CancelBackendSetupResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn get_memory_access(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::GetMemoryAccessRequest>,
    ) -> ServiceResult<pb::GetMemoryAccessResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn apply_memory_access(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ApplyMemoryAccessRequest>,
    ) -> ServiceResult<pb::ApplyMemoryAccessResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }

    async fn reconnect_memory(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ReconnectMemoryRequest>,
    ) -> ServiceResult<pb::ReconnectMemoryResponse> {
        Err(ConnectError::unimplemented("no agent yet"))
    }
}
