//! Node 的各部分怎样用到同一个 [`HubClient`]：界面的转发、变更订阅、助手的提问、导出。
//!
//! 交给界面的错误只有两类要特别处理：没有得到 Hub 的结论，与 Hub 不再接受这台设备（[`interface_error`]）。

use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub;
use bytes::Bytes;
use connectrpc::client::CallOptions;
use connectrpc::{ConnectError, ErrorCode};
use futures::future::BoxFuture;
use futures::stream::{BoxStream, StreamExt, TryStreamExt};
use http::{Request, Response};
use http_body_util::BodyExt;

use super::assistant::{AnswerStream, AssistantHub};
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

/// 界面的调用没有得到 Hub 的结论时，`recheck`：看着连接的一方平时隔半分钟才确认一次，等不到那时再说断了。
pub struct RecheckedForward<F> {
    pub hub: Arc<dyn HubForward>,
    pub recheck: Arc<F>,
}

impl<F: Fn() + Send + Sync + 'static> HubForward for RecheckedForward<F> {
    fn forward(
        &self,
        request: Request<Bytes>,
        priority: Priority,
    ) -> BoxFuture<'static, Result<Response<Body>, ConnectError>> {
        let (response, recheck) = (self.hub.forward(request, priority), self.recheck.clone());
        Box::pin(async move {
            let response = response.await;
            if response.as_ref().is_err_and(|error| error.code == ErrorCode::Unavailable) {
                recheck();
            }
            response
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

impl AssistantHub for HubClient {
    fn prepare_turn(
        &self,
        request: hub::PrepareTurnRequest,
    ) -> BoxFuture<'static, Result<hub::PrepareTurnResponse, ConnectError>> {
        let client = self.with_priority(Priority::Interactive).service(hub::AssistantServiceClient::new);
        Box::pin(async move {
            let response = client.prepare_turn(request).await.map_err(|error| interface_error(error.into()))?;
            Ok(response.into_owned())
        })
    }

    fn ask(&self, request: hub::AskRequest) -> BoxFuture<'static, Result<AnswerStream, ConnectError>> {
        let client = self.with_priority(Priority::Interactive).service(hub::AssistantServiceClient::new);
        Box::pin(async move {
            let stream = client.ask(request).await.map_err(|error| interface_error(error.into()))?;
            let answer: BoxStream<'static, _> = messages!(stream);
            Ok(answer)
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

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;

    struct Refusing(ConnectError);

    impl HubForward for Refusing {
        fn forward(&self, _: Request<Bytes>, _: Priority) -> BoxFuture<'static, Result<Response<Body>, ConnectError>> {
            let error = ConnectError::new(self.0.code, "refused");
            Box::pin(std::future::ready(Err(error)))
        }
    }

    #[tokio::test]
    async fn the_connection_is_looked_at_again_when_a_call_gets_no_answer() {
        let rechecked = |error| async move {
            let count = Arc::new(Mutex::new(0));
            let counted = count.clone();
            let recheck = Arc::new(move || *counted.lock().unwrap() += 1);
            let forward = RecheckedForward { hub: Arc::new(Refusing(error)), recheck };
            assert!(forward.forward(Request::default(), Priority::Interactive).await.is_err());
            *count.lock().unwrap()
        };
        assert_eq!(rechecked(ConnectError::unavailable("")).await, 1);
        // 不再接受这台设备：是 Hub 的结论。
        assert_eq!(rechecked(ConnectError::unauthenticated("")).await, 0);
    }
}
