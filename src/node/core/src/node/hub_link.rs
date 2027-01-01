//! Node 的各部分怎样用到同一个 [`HubClient`]：界面的转发、变更订阅、导出、助手。
//!
//! 交给界面的错误只有两类要特别处理：没有得到 Hub 的结论，与 Hub 不再接受这台设备（[`interface_error`]）。

use std::time::Duration;

use amai_contract::hub;
use bytes::Bytes;
use connectrpc::ConnectError;
use connectrpc::client::CallOptions;
use futures::future::BoxFuture;
use futures::stream::{StreamExt, TryStreamExt};
use http::{Request, Response};
use http_body_util::BodyExt;

use super::assistant::AssistantHub;
use super::changes::{ChangeSource, ChangeStream};
use crate::export::{ExportHub, JsonStream, MarkdownStream};
use crate::hub::{HubClient, HubError, Priority};
use crate::service::{Body, HubForward, interface_error};

/// 导出时 Hub 先把全部内容整理好才发出第一条，数据多时远不止平常调用的时限。
const EXPORT_TIMEOUT: Duration = Duration::from_secs(600);

impl HubForward for HubClient {
    fn forward(
        &self,
        request: Request<Bytes>,
        priority: Priority,
    ) -> BoxFuture<'static, Result<Response<Body>, ConnectError>> {
        let hub = self.with_priority(priority);
        Box::pin(async move {
            let response = hub.forward(request).await.map_err(interface_error)?;
            Ok(response.map(|body| body.map_err(Into::into).boxed_unsync()))
        })
    }
}

/// 把生成的客户端给出的流变成拥有所有权的消息流。丢弃它即断开。
macro_rules! messages {
    ($stream:expr) => {
        futures::stream::try_unfold($stream, |mut stream| async move {
            let message = stream.message().await?;
            Ok::<_, ConnectError>(message.map(|message| (message.to_owned_message(), stream)))
        })
        .map_err(|error| interface_error(HubError::from(error)))
        .boxed()
    };
}

impl ChangeSource for HubClient {
    fn watch(&self, cursor: String) -> BoxFuture<'static, Result<ChangeStream, ConnectError>> {
        let client = self.service(hub::StatusServiceClient::new);
        Box::pin(async move {
            let request = hub::WatchChangesRequest { cursor, ..Default::default() };
            let stream = client.watch_changes(request).await?;
            Ok(messages!(stream))
        })
    }
}

impl ExportHub for HubClient {
    fn markdown(
        &self,
        request: hub::ExportMarkdownRequest,
    ) -> BoxFuture<'static, Result<MarkdownStream, ConnectError>> {
        let client = self.service(hub::ExportServiceClient::new);
        Box::pin(async move {
            let options = CallOptions::default().with_timeout(EXPORT_TIMEOUT);
            let stream = client.export_markdown_with_options(request, options).await;
            let stream = stream.map_err(|error| interface_error(error.into()))?;
            let files: MarkdownStream = messages!(stream);
            Ok(files)
        })
    }

    fn confirm(&self, request: hub::ConfirmMarkdownExportRequest) -> BoxFuture<'static, Result<(), ConnectError>> {
        let client = self.service(hub::ExportServiceClient::new);
        Box::pin(async move {
            client.confirm_markdown_export(request).await.map(drop).map_err(|error| interface_error(error.into()))
        })
    }

    fn json(&self) -> BoxFuture<'static, Result<JsonStream, ConnectError>> {
        let client = self.service(hub::ExportServiceClient::new);
        Box::pin(async move {
            let request = hub::ExportJSONRequest::default();
            let options = CallOptions::default().with_timeout(EXPORT_TIMEOUT);
            let stream = client.export_json_with_options(request, options).await;
            let stream = stream.map_err(|error| interface_error(error.into()))?;
            let pieces: JsonStream = messages!(stream);
            Ok(pieces)
        })
    }
}

impl AssistantHub for HubClient {
    fn sessions(&self, limit: usize) -> BoxFuture<'static, Result<Vec<hub::AssistantSessionSummary>, HubError>> {
        let client = self.with_priority(Priority::Interactive).service(hub::AssistantServiceClient::new);
        let limit = i32::try_from(limit).unwrap_or(i32::MAX);
        let request = hub::ListAssistantSessionsRequest { limit, ..Default::default() };
        Box::pin(async move { Ok(client.list_assistant_sessions(request).await?.into_owned().sessions) })
    }

    fn transcript(&self, session_id: String) -> BoxFuture<'static, Result<Vec<hub::AssistantMessage>, HubError>> {
        let client = self.with_priority(Priority::Interactive).service(hub::AssistantServiceClient::new);
        let request = hub::GetAssistantTranscriptRequest { session_id, ..Default::default() };
        Box::pin(async move { Ok(client.get_assistant_transcript(request).await?.into_owned().messages) })
    }

    fn delete(&self, session_id: String) -> BoxFuture<'static, Result<(), HubError>> {
        let client = self.with_priority(Priority::Interactive).service(hub::AssistantServiceClient::new);
        let request = hub::DeleteAssistantSessionRequest { session_id, ..Default::default() };
        Box::pin(async move { Ok(client.delete_assistant_session(request).await.map(drop)?) })
    }

    fn device_name(&self) -> BoxFuture<'static, Result<Option<String>, HubError>> {
        let client = self.with_priority(Priority::Interactive).service(hub::PairingServiceClient::new);
        Box::pin(async move {
            let devices = client.list_devices(hub::ListDevicesRequest::default()).await?.into_owned().devices;
            let own = devices.into_iter().find(|device| device.is_caller);
            Ok(own.map(|device| device.name).filter(|name| !name.is_empty()))
        })
    }
}
