//! 证书指纹的固定：对方不是配对过的 Hub 时，一个字节的请求都不能发出去。

mod hub_support;

use std::io::ErrorKind;
use std::sync::Arc;
use std::time::Duration;

use amai_node_core::hub::auth::{AccessToken, HubAuthenticator};
use amai_node_core::hub::endpoint::{Fingerprint, HostPort, RemoteHubAddress, seen_address};
use amai_node_core::hub::errors::HubTransportError;
use amai_node_core::hub::{HubClient, HubEndpoint, HubError};
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use http::{HeaderMap, Method, Response, StatusCode};
use hub_support::tls::{Identity, TlsListener};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

const TIMEOUT: Duration = Duration::from_secs(10);

struct Token;

impl HubAuthenticator for Token {
    fn token<'a>(
        &'a self,
        _hub: &'a HubClient,
        _rejected: Option<&'a AccessToken>,
    ) -> BoxFuture<'a, Result<AccessToken, HubError>> {
        async { Ok(AccessToken::new("secret").unwrap()) }.boxed()
    }
}

async fn get(address: HostPort, fingerprint: Fingerprint) -> Result<Response<Bytes>, HubError> {
    let endpoint = HubEndpoint::Remote(RemoteHubAddress { address, fingerprint });
    let hub = HubClient::new(endpoint, Arc::new(Token)).with_timeout(TIMEOUT);
    hub.http(Method::GET, "/v1/admin/host-settings", HeaderMap::new(), Bytes::new(), None).await
}

/// 接受一条连接，返回握手之后收到的全部内容。对方没有完成握手时是 `None`。
async fn received(listener: &TlsListener) -> Option<Vec<u8>> {
    let mut stream = listener.accept().await.ok()?;
    let mut received = Vec::new();
    let mut buffer = [0; 4096];
    while !received.ends_with(b"\r\n\r\n") {
        match stream.read(&mut buffer).await {
            Ok(read) if read > 0 => received.extend_from_slice(&buffer[..read]),
            _ => return Some(received),
        }
    }
    stream.write_all(b"HTTP/1.1 200 X\r\nContent-Length: 2\r\n\r\nok").await.unwrap();
    Some(received)
}

#[tokio::test]
async fn requests_go_only_to_the_holder_of_the_pinned_certificate() {
    let hub = Identity::generate();
    let pinned = hub.fingerprint();
    let listener = TlsListener::bind(hub).await;
    let (reply, seen) = tokio::join!(get(listener.address(), pinned), received(&listener));
    assert_eq!(reply.unwrap().body().as_ref(), b"ok");
    let request = String::from_utf8(seen.unwrap()).unwrap();
    assert!(request.starts_with("GET /v1/admin/host-settings HTTP/1.1\r\n") && request.contains("Bearer secret"));

    // 另一张证书。
    let listener = TlsListener::bind(Identity::generate()).await;
    let (reply, seen) = tokio::join!(get(listener.address(), pinned), received(&listener));
    assert_eq!((reply.unwrap_err(), seen), (HubTransportError::IdentityMismatch.into(), None));
}

#[tokio::test]
async fn the_right_certificate_without_its_key_is_refused() {
    let hub = Identity::generate();
    let pinned = hub.fingerprint();
    let listener = TlsListener::bind(Identity::generate().claiming(&hub)).await;
    let (reply, seen) = tokio::join!(get(listener.address(), pinned), received(&listener));
    assert_eq!((reply.unwrap_err(), seen), (HubTransportError::IdentityMismatch.into(), None));
    // 看一眼证书时同样要核对对方持有私钥，否则记下来的指纹没有意义。
    let (seen, _) = tokio::join!(seen_address(listener.address(), TIMEOUT), received(&listener));
    assert_eq!(seen, Err(HubTransportError::IdentityMismatch));
}

#[tokio::test]
async fn looking_at_a_certificate_sends_nothing() {
    let hub = Identity::generate();
    let fingerprint = hub.fingerprint();
    let listener = TlsListener::bind(hub).await;
    let (address, sent) = tokio::join!(seen_address(listener.address(), TIMEOUT), received(&listener));
    assert_eq!(address, Ok(RemoteHubAddress { address: listener.address(), fingerprint }));
    assert_eq!(sent, Some(Vec::new()));
}

#[tokio::test]
async fn something_that_is_not_a_hub_is_unreachable() {
    // 说的是明文 HTTP。
    let plain = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let address: HostPort = plain.local_addr().unwrap().to_string().parse().unwrap();
    let answer = async {
        let (mut stream, _) = plain.accept().await.unwrap();
        stream.write_all(b"HTTP/1.1 400 Bad Request\r\n\r\n").await.unwrap();
        stream
    };
    let (seen, _stream) = tokio::join!(seen_address(address.clone(), TIMEOUT), answer);
    assert_eq!(seen, Err(HubTransportError::Unreachable(ErrorKind::InvalidData)));

    // 接受了连接，一直不说话。
    let silent = seen_address(address.clone(), Duration::from_millis(200)).await;
    assert_eq!(silent, Err(HubTransportError::TimedOut));

    // 没有人在听。
    drop(plain);
    let nobody = seen_address(address.clone(), TIMEOUT).await;
    assert_eq!(nobody, Err(HubTransportError::Unreachable(ErrorKind::ConnectionRefused)));
    assert_eq!(
        get(address, Fingerprint::of(b"")).await.unwrap_err(),
        HubTransportError::Unreachable(ErrorKind::ConnectionRefused).into()
    );
}

/// 每条连接各核对一次：刚有过一次成功的连接，之后换了证书照样拒绝。
#[tokio::test]
async fn every_connection_is_checked() {
    let hub = Identity::generate();
    let fingerprint = hub.fingerprint();
    let mut listener = TlsListener::bind(hub).await;
    let endpoint = HubEndpoint::Remote(RemoteHubAddress { address: listener.address(), fingerprint });
    let client = HubClient::new(endpoint, Arc::new(Token)).with_timeout(TIMEOUT);
    let call = || client.http(Method::GET, "/", HeaderMap::new(), Bytes::new(), None);
    let (reply, _) = tokio::join!(call(), received(&listener));
    assert_eq!(reply.unwrap().status(), StatusCode::OK);
    client.close_idle();
    listener.become_another(Identity::generate());
    let (reply, seen) = tokio::join!(call(), received(&listener));
    assert_eq!((reply.unwrap_err(), seen), (HubTransportError::IdentityMismatch.into(), None));
}
