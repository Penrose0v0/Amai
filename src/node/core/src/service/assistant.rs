//! `amai.node.v1.AssistantService`：助手面板。
//!
//! 面板自己的状态，与 Amai Agent 的对话，以及等待批准的操作。

use std::sync::Arc;
use std::time::Duration;

use amai_contract::node as pb;
use amai_contract::node::AssistantService;
use connectrpc::{ConnectError, RequestContext, Response, ServiceRequest, ServiceResult, ServiceStream};
use futures::StreamExt;
use tokio_stream::wrappers::WatchStream;

use crate::agent::types::{Choice, Effort, Model, Models};
use crate::node::agent::ChosenAgent;
use crate::node::approvals::Approvals;
use crate::node::assistant::{Asked, Assistant, PanelOptions, Question};
use crate::node::shell::{Navigator, Shell};
use crate::node::updates::{distinct, updates};

/// 流式文字的几个字合并到一起发：每秒至多 20 次。
const INTERVAL: Duration = Duration::from_millis(50);

fn outcome(asked: Asked) -> (pb::AskOutcome, Option<pb::AgentProblem>) {
    match asked {
        Asked::Started => (pb::AskOutcome::Started, None),
        Asked::Withheld => (pb::AskOutcome::Withheld, None),
        Asked::Canceled => (pb::AskOutcome::Canceled, None),
        Asked::Failed(problem) => (pb::AskOutcome::Failed, Some(problem)),
    }
}

fn model_message(Model { id, name, description, efforts, default_effort }: Model) -> pb::Model {
    let effort = |Effort { id, name, description }| pb::Effort { id, name, description, ..Default::default() };
    let efforts = efforts.into_iter().map(effort).collect();
    pb::Model { id, name, description, efforts, default_effort, ..Default::default() }
}

pub struct AssistantApi {
    pub chosen: Arc<ChosenAgent>,
    pub approvals: Arc<Approvals>,
    pub assistant: Arc<Assistant>,
    pub shell: Arc<dyn Shell>,
    pub navigator: Arc<Navigator>,
    /// 记住面板的选项，下次启动时沿用。
    pub save_options: Box<dyn Fn(PanelOptions) + Send + Sync>,
}

#[expect(refining_impl_trait, reason = "返回具体的消息类型，调用方只有生成的路由")]
impl AssistantService for AssistantApi {
    // MARK: 对话

    async fn watch_conversation(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchConversationRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchConversationResponse>> {
        let versions = [self.chosen.agent().subscribe(), self.assistant.subscribe()];
        Response::stream_ok(updates(versions, INTERVAL, self.assistant.conversation_updates()).map(Ok))
    }

    async fn ask(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::AskRequest>,
    ) -> ServiceResult<pb::AskResponse> {
        if request.question.trim().is_empty() && request.files.is_empty() {
            return Err(ConnectError::invalid_argument("a question is required"));
        }
        let question = Question {
            text: request.question.to_owned(),
            files: request.files.iter().map(|id| (*id).to_owned()).collect(),
            replaces_last: request.replace_last,
        };
        let (outcome, problem) = outcome(self.assistant.ask(question).await);
        Response::ok(pb::AskResponse { outcome: outcome.into(), problem: problem.into(), ..Default::default() })
    }

    async fn prepare_file(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::PrepareFileRequest>,
    ) -> ServiceResult<pb::PrepareFileResponse> {
        if request.id.is_empty() {
            return Err(ConnectError::invalid_argument("an identifier is required"));
        }
        let problem = self.assistant.prepare_file(request.id, request.name, request.data, request.first).err().into();
        Response::ok(pb::PrepareFileResponse { problem, ..Default::default() })
    }

    async fn regenerate(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::RegenerateRequest>,
    ) -> ServiceResult<pb::RegenerateResponse> {
        let (outcome, problem) = outcome(self.assistant.regenerate().await);
        Response::ok(pb::RegenerateResponse { outcome: outcome.into(), problem: problem.into(), ..Default::default() })
    }

    async fn stop(&self, _: RequestContext, _: ServiceRequest<'_, pb::StopRequest>) -> ServiceResult<pb::StopResponse> {
        let problem = self.assistant.stop_answering().await.err().into();
        Response::ok(pb::StopResponse { problem, ..Default::default() })
    }

    async fn start_conversation(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::StartConversationRequest>,
    ) -> ServiceResult<pb::StartConversationResponse> {
        self.assistant.start_new();
        Response::ok(pb::StartConversationResponse::default())
    }

    async fn open_conversation(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::OpenConversationRequest>,
    ) -> ServiceResult<pb::OpenConversationResponse> {
        let problem = self.assistant.open(request.id, request.archived).await.err().into();
        Response::ok(pb::OpenConversationResponse { problem, ..Default::default() })
    }

    async fn choose_answering(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::ChooseAnsweringRequest>,
    ) -> ServiceResult<pb::ChooseAnsweringResponse> {
        let mut choice = Choice {
            permissions: request.permissions.map(str::to_owned),
            effort: request.effort.map(str::to_owned),
            ..Choice::default()
        };
        if let Some(model) = request.model.as_option() {
            if model.backend.is_empty() {
                return Err(ConnectError::invalid_argument("a backend is required"));
            }
            (choice.backend, choice.model) = (Some(model.backend.to_owned()), Some(model.model.to_owned()));
        }
        let problem = self.chosen.choose(choice).await.err().into();
        Response::ok(pb::ChooseAnsweringResponse { problem, ..Default::default() })
    }

    async fn list_models(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::ListModelsRequest>,
    ) -> ServiceResult<pb::ListModelsResponse> {
        Response::ok(match self.chosen.models(request.backend).await {
            Ok(Models { default, models }) => pb::ListModelsResponse {
                models: models.into_iter().map(model_message).collect(),
                default_model: default,
                ..Default::default()
            },
            Err(problem) => pb::ListModelsResponse { problem: Some(problem).into(), ..Default::default() },
        })
    }

    async fn list_conversations(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::ListConversationsRequest>,
    ) -> ServiceResult<pb::ListConversationsResponse> {
        let conversations = self.assistant.conversations(request.query).await;
        Response::ok(pb::ListConversationsResponse { conversations, ..Default::default() })
    }

    async fn rename_conversation(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::RenameConversationRequest>,
    ) -> ServiceResult<pb::RenameConversationResponse> {
        if request.title.trim().is_empty() {
            return Err(ConnectError::invalid_argument("a title is required"));
        }
        let problem = self.assistant.rename(request.id, request.title).await.err().into();
        Response::ok(pb::RenameConversationResponse { problem, ..Default::default() })
    }

    async fn delete_conversation(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::DeleteConversationRequest>,
    ) -> ServiceResult<pb::DeleteConversationResponse> {
        if request.id.is_empty() {
            return Err(ConnectError::invalid_argument("a conversation is required"));
        }
        let problem = self.assistant.delete(request.id, request.archived).await.err().into();
        Response::ok(pb::DeleteConversationResponse { problem, ..Default::default() })
    }

    async fn delete_all_conversations(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::DeleteAllConversationsRequest>,
    ) -> ServiceResult<pb::DeleteAllConversationsResponse> {
        let (left, problem) = self.assistant.delete_all().await;
        let left = i32::try_from(left).unwrap_or(i32::MAX);
        Response::ok(pb::DeleteAllConversationsResponse { left, problem: problem.into(), ..Default::default() })
    }

    // MARK: 等用户批准的操作

    async fn watch_approvals(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchApprovalsRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchApprovalsResponse>> {
        let approvals = self.approvals.clone();
        let versions = approvals.versions();
        Response::stream_ok(updates(versions, INTERVAL, distinct(move || approvals.current())).map(Ok))
    }

    async fn decide_approval(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::DecideApprovalRequest>,
    ) -> ServiceResult<pb::DecideApprovalResponse> {
        // 不认识的选择按拒绝处理。
        let choice = request.choice.as_known().unwrap_or(pb::ApprovalChoice::Deny);
        self.approvals.decide(request.id, choice).await?;
        Response::ok(pb::DecideApprovalResponse::default())
    }

    async fn stop_lease(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::StopLeaseRequest>,
    ) -> ServiceResult<pb::StopLeaseResponse> {
        let capability = request.capability.as_known().unwrap_or_default();
        self.approvals.stop_lease(request.principal, request.device_id, capability).await?;
        Response::ok(pb::StopLeaseResponse::default())
    }

    // MARK: 面板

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
    use connectrpc::client::{ClientConfig, ServiceTransport};
    use connectrpc::{ErrorCode, Router};

    use super::*;
    use crate::hub::auth::LocalTokenAuthenticator;
    use crate::hub::testing::local_endpoint;
    use crate::instance::LocalEndpoint;
    use crate::node::assistant::testing;
    use crate::node::shell::RecordingShell;

    type Client = AssistantServiceClient<ServiceTransport<connectrpc::ConnectRpcService<Router>>>;

    struct Fixture {
        client: Client,
        shell: Arc<RecordingShell>,
        navigator: Arc<Navigator>,
        saved: Arc<Mutex<Vec<PanelOptions>>>,
    }

    fn fixture() -> Fixture {
        let testing::Fixture { assistant, chosen, shell, .. } = testing::Fixture::new(None);
        let navigator = Navigator::new(shell.clone());
        let saved = Arc::new(Mutex::new(Vec::new()));
        let nowhere = local_endpoint(&LocalEndpoint::Socket("/nowhere".into()));
        let hub = crate::hub::HubClient::new(nowhere, Arc::new(LocalTokenAuthenticator::new("/nowhere".as_ref())));
        let api = AssistantApi {
            approvals: Approvals::new(chosen.clone(), assistant.clone(), hub, shell.clone()),
            chosen,
            assistant,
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
    async fn a_question_and_a_conversation_have_to_be_named() {
        let client = fixture().client;
        let empty = client.ask(pb::AskRequest { question: " \n".into(), ..Default::default() }).await;
        assert_eq!(empty.unwrap_err().code, ErrorCode::InvalidArgument);
        // 空的标识在 Hub 上表示全部。
        let all =
            client.delete_conversation(pb::DeleteConversationRequest { archived: true, ..Default::default() }).await;
        assert_eq!(all.unwrap_err().code, ErrorCode::InvalidArgument);
        let asked =
            client.ask(pb::AskRequest { question: "hi".into(), ..Default::default() }).await.unwrap().into_owned();
        assert_eq!(asked.outcome.as_known(), Some(pb::AskOutcome::Failed));
        let problem = asked.problem.into_option().unwrap();
        assert_eq!(problem.kind.as_known(), Some(pb::AgentProblemKind::Unreachable));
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
