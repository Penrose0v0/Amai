//! `amai.node.v1.AssistantService`：助手面板。
//!
//! 面板自己的状态，与 Amai Agent 的对话，以及等待批准的操作。

use std::sync::Arc;

use amai_contract::node as pb;
use amai_contract::node::AssistantService;
use connectrpc::{ConnectError, RequestContext, Response, ServiceRequest, ServiceResult, ServiceStream};
use futures::StreamExt;
use tokio_stream::wrappers::WatchStream;

use crate::node::assistant::{Assistant, PanelOptions};
use crate::node::shell::{Navigator, Shell};

pub struct AssistantApi {
    pub assistant: Arc<Assistant>,
    pub shell: Arc<dyn Shell>,
    pub navigator: Arc<Navigator>,
    /// 记住面板的选项，下次启动时沿用。
    pub save_options: Box<dyn Fn(PanelOptions) + Send + Sync>,
}

#[expect(refining_impl_trait, reason = "返回具体的消息类型，调用方只有生成的路由")]
impl AssistantService for AssistantApi {
    async fn ask(&self, _: RequestContext, _: ServiceRequest<'_, pb::AskRequest>) -> ServiceResult<pb::AskResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn regenerate(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::RegenerateRequest>,
    ) -> ServiceResult<pb::RegenerateResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn stop(&self, _: RequestContext, _: ServiceRequest<'_, pb::StopRequest>) -> ServiceResult<pb::StopResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn start_conversation(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::StartConversationRequest>,
    ) -> ServiceResult<pb::StartConversationResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn open_conversation(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::OpenConversationRequest>,
    ) -> ServiceResult<pb::OpenConversationResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn list_conversations(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ListConversationsRequest>,
    ) -> ServiceResult<pb::ListConversationsResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn delete_conversation(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::DeleteConversationRequest>,
    ) -> ServiceResult<pb::DeleteConversationResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn delete_all_conversations(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::DeleteAllConversationsRequest>,
    ) -> ServiceResult<pb::DeleteAllConversationsResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn decide_approval(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::DecideApprovalRequest>,
    ) -> ServiceResult<pb::DecideApprovalResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn stop_lease(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::StopLeaseRequest>,
    ) -> ServiceResult<pb::StopLeaseResponse> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn watch_conversation(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchConversationRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchConversationResponse>> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn watch_approvals(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchApprovalsRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchApprovalsResponse>> {
        Err(ConnectError::unimplemented("not connected to an agent yet"))
    }

    async fn watch_panel(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchPanelRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchPanelResponse>> {
        let states = WatchStream::new(self.assistant.watch_panel());
        Response::stream_ok(
            states.map(|state| Ok(pb::WatchPanelResponse { state: Some(state).into(), ..Default::default() })),
        )
    }

    async fn set_panel_options(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SetPanelOptionsRequest>,
    ) -> ServiceResult<pb::SetPanelOptionsResponse> {
        let current = self.assistant.watch_panel().borrow().clone();
        let options = PanelOptions {
            pinned: request.pinned.unwrap_or(current.pinned),
            attach_screen: request.attach_screen.unwrap_or(current.attach_screen),
        };
        self.assistant.set_options(options);
        (self.save_options)(options);
        let state = self.assistant.watch_panel().borrow().clone();
        Response::ok(pb::SetPanelOptionsResponse { state: Some(state).into(), ..Default::default() })
    }

    async fn close_panel(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ClosePanelRequest>,
    ) -> ServiceResult<pb::ClosePanelResponse> {
        self.shell.hide_panel();
        Response::ok(pb::ClosePanelResponse::default())
    }

    /// 某一天的活动，或它所在的记忆类别。
    async fn open_source(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::OpenSourceRequest>,
    ) -> ServiceResult<pb::OpenSourceResponse> {
        const DAILY: &str = "daily";
        let source = request.to_owned_message().source.into_option().unwrap_or_default();
        match source.date.filter(|date| source.category == DAILY && !date.is_empty()) {
            Some(day) => self.navigator.show_activity(&day),
            // 每日记录不是记忆类别：没有给出日期时打开全部。
            None if source.category == DAILY => self.navigator.show_memory(""),
            None => self.navigator.show_memory(&source.category),
        }
        Response::ok(pb::OpenSourceResponse::default())
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use amai_contract::hub;
    use amai_contract::node::{AssistantServiceClient, AssistantServiceExt};
    use connectrpc::Router;
    use connectrpc::client::{ClientConfig, ServiceTransport};

    use super::*;
    use crate::node::screen_context::testing::{FakeLive, reader};
    use crate::node::shell::RecordingShell;

    type Client = AssistantServiceClient<ServiceTransport<connectrpc::ConnectRpcService<Router>>>;

    struct Fixture {
        client: Client,
        shell: Arc<RecordingShell>,
        navigator: Arc<Navigator>,
        saved: Arc<Mutex<Vec<PanelOptions>>>,
    }

    fn fixture() -> Fixture {
        let shell = Arc::new(RecordingShell::default());
        let navigator = Navigator::new(shell.clone());
        let saved = Arc::new(Mutex::new(Vec::new()));
        let api = AssistantApi {
            assistant: Assistant::new(
                reader(Arc::new(FakeLive::new(Vec::new())), Arc::default()),
                PanelOptions::default(),
            ),
            shell: shell.clone(),
            navigator: navigator.clone(),
            save_options: Box::new({
                let saved = saved.clone();
                move |options| saved.lock().unwrap().push(options)
            }),
        };
        let service = connectrpc::ConnectRpcService::new(Arc::new(api).register(Router::new()));
        let config = ClientConfig::new("http://node".parse().unwrap());
        Fixture { client: Client::new(ServiceTransport::new(service), config), shell, navigator, saved }
    }

    #[tokio::test]
    async fn panel_options_change_one_at_a_time_and_are_remembered() {
        let fixture = fixture();
        let set = |pinned, attach_screen| {
            fixture.client.set_panel_options(pb::SetPanelOptionsRequest { pinned, attach_screen, ..Default::default() })
        };
        set(Some(true), None).await.unwrap();
        let state = set(None, Some(true)).await.unwrap().into_owned().state.into_option().unwrap();
        assert!(state.pinned && state.attach_screen);
        let last = *fixture.saved.lock().unwrap().last().unwrap();
        assert_eq!(last, PanelOptions { pinned: true, attach_screen: true });
        let mut panel = fixture.client.watch_panel(pb::WatchPanelRequest::default()).await.unwrap();
        let first = panel.message().await.unwrap().unwrap().to_owned_message();
        assert_eq!(first.state.into_option(), Some(state));
    }

    #[tokio::test]
    async fn sources_open_in_the_main_window() {
        let fixture = fixture();
        let open = async |category: &str, date: Option<&str>| {
            let source = hub::AssistantMemorySource {
                category: category.into(),
                date: date.map(str::to_owned),
                ..Default::default()
            };
            let request = pb::OpenSourceRequest { source: Some(source).into(), ..Default::default() };
            fixture.client.open_source(request).await.unwrap();
            fixture.navigator.watch(pb::Window::Main).unwrap().next().await.unwrap()
        };
        let day = pb::ActivityDay { day: "2026-12-26".into(), ..Default::default() };
        assert_eq!(open("daily", Some("2026-12-26")).await, day.into());
        let category = |name: &str| pb::MemoryCategory { category: name.into(), ..Default::default() };
        assert_eq!(open("daily", None).await, category("").into());
        // 主题记忆的来源也可能带着日期。
        assert_eq!(open("work", Some("2026-12-26")).await, category("work").into());

        fixture.shell.take_calls();
        fixture.client.close_panel(pb::ClosePanelRequest::default()).await.unwrap();
        assert_eq!(fixture.shell.take_calls(), ["hide panel"]);
    }
}
