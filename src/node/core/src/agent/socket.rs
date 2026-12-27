//! 到 Agent 的 WebSocket。对方的 ping 在读取时自动回应。

use std::time::Duration;

use futures::{Stream, StreamExt};
use http::{HeaderValue, header};
use serde::de::DeserializeOwned;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::error::ProtocolError;
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::tungstenite::{Error as SocketError, Message};

use super::client::{MAX_REPLY, refusal};
use super::endpoint::{AgentEndpoint, AgentError};
use super::types::decode;
use crate::hub::endpoint::HubIo;

const OPEN_TIMEOUT: Duration = Duration::from_secs(10);

pub(super) type Socket = WebSocketStream<Box<dyn HubIo>>;

pub(super) async fn open(endpoint: &AgentEndpoint, path: &str) -> Result<Socket, AgentError> {
    let opening = async {
        // 加密与否由下面的连接决定，这里的地址只用来写请求头。
        let mut request = format!("ws://{}{path}", endpoint.authority())
            .into_client_request()
            .map_err(|_| AgentError::InvalidAddress)?;
        let token = format!("Bearer {}", endpoint.token().await?.as_str());
        let mut token = HeaderValue::from_str(&token).map_err(|_| AgentError::Malformed("token"))?;
        token.set_sensitive(true);
        request.headers_mut().insert(header::AUTHORIZATION, token);
        let config = WebSocketConfig::default().max_message_size(Some(MAX_REPLY)).max_frame_size(Some(MAX_REPLY));
        let stream = endpoint.dial().await?;
        match tokio_tungstenite::client_async_with_config(request, stream, Some(config)).await {
            Ok((socket, _)) => Ok(socket),
            Err(SocketError::Http(response)) => {
                Err(refusal(response.status(), response.body().as_deref().unwrap_or_default()))
            }
            Err(error) => Err(closed(&error)),
        }
    };
    tokio::time::timeout(OPEN_TIMEOUT, opening).await.map_err(|_| AgentError::Unreachable("timed out"))?
}

/// 下一条消息；`None` 是对方关闭了连接。可以中途放弃，不会丢掉消息。
pub(super) async fn receive<T: DeserializeOwned>(
    socket: &mut (impl Stream<Item = Result<Message, SocketError>> + Unpin),
    what: &'static str,
    mut on_pong: impl FnMut(),
) -> Result<Option<T>, AgentError> {
    loop {
        match socket.next().await {
            Some(Ok(Message::Text(text))) => return decode(what, text.as_bytes()).map(Some),
            Some(Ok(Message::Binary(bytes))) => return decode(what, &bytes).map(Some),
            Some(Ok(Message::Pong(_))) => on_pong(),
            Some(Ok(Message::Ping(_) | Message::Frame(_))) => {}
            Some(Ok(Message::Close(_))) | None => return Ok(None),
            Some(Err(error)) => return Err(closed(&error)),
        }
    }
}

/// 库的错误文字里可能有消息的内容，只留类别。
pub(super) fn closed(error: &SocketError) -> AgentError {
    match error {
        SocketError::Capacity(_) => AgentError::Malformed("message: too large"),
        // 对方没有告别就断开了：进程被杀，或机器断了网。
        SocketError::Protocol(
            ProtocolError::HandshakeIncomplete
            | ProtocolError::ResetWithoutClosingHandshake
            | ProtocolError::SendAfterClosing
            | ProtocolError::ReceivedAfterClosing,
        ) => AgentError::Unreachable("closed"),
        SocketError::Protocol(_) | SocketError::Utf8(_) => AgentError::Malformed("WebSocket messages"),
        _ => AgentError::Unreachable("closed"),
    }
}
