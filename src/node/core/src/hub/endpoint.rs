//! Hub 在哪里、怎样连上它（docs/host-client-architecture.md §6.2、§6.3）。
//!
//! 同机走 Unix socket（Windows 上是命名管道）：明文，身份由访问权限、对端用户与令牌保证。其他情况走 TCP 上的 TLS 1.3，按证书指纹固定：
//! Hub 的证书是自签的，不做链校验，也不看名称与系统的信任设置，系统信任的证书指纹不符照样拒绝。
//! 没有"第一次连接时信任"：指纹来自带外通道，或在配对时看到、并由验证码的双向证明确认过（[`super::pairing`]）。

use std::fmt;
use std::io;
use std::str::FromStr;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use http::Uri;
use hyper_util::client::legacy::connect::HttpConnector;
use rustls::client::Resumption;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{CertificateError, ClientConfig, DigitallySignedStruct, SignatureScheme};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio_rustls::TlsConnector;
use tower::ServiceExt;

use super::errors::{HubTransportError, io_kind};
use crate::instance::LocalEndpoint;
use crate::platform::Platform;

/// 地址没有写端口时用它。
pub const DEFAULT_PORT: u16 = 47_800;

/// 建立 TCP 连接的上限。对方睡着了或不在这个网络上时没有任何回应，不能等到系统的上限（一分钟以上）。
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// Hub 证书 DER 的 SHA-256。
#[derive(Clone, Copy, Eq)]
pub struct Fingerprint([u8; 32]);

impl Fingerprint {
    pub fn of(der: &[u8]) -> Self {
        Self(Sha256::digest(der).into())
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    /// 前 16 位十六进制：这个 Hub 在设备上的目录名。
    pub fn key(&self) -> String {
        hex::encode(&self.0[..8])
    }
}

impl PartialEq for Fingerprint {
    fn eq(&self, other: &Self) -> bool {
        self.0.ct_eq(&other.0).into()
    }
}

impl fmt::Display for Fingerprint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&hex::encode(self.0))
    }
}

impl fmt::Debug for Fingerprint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Fingerprint({}…)", self.key())
    }
}

/// 地址或指纹的格式不对。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("not a hub address")]
pub struct InvalidAddress;

impl FromStr for Fingerprint {
    type Err = InvalidAddress;

    /// 64 位十六进制，不分大小写，允许首尾的空白（从终端里复制时常带换行）。
    fn from_str(text: &str) -> Result<Self, InvalidAddress> {
        let mut bytes = [0; 32];
        hex::decode_to_slice(text.trim(), &mut bytes).map_err(|_| InvalidAddress)?;
        Ok(Self(bytes))
    }
}

/// `主机:端口`。
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct HostPort {
    /// 主机名或 IP，IPv6 不带方括号。
    host: String,
    port: u16,
}

impl HostPort {
    pub fn host(&self) -> &str {
        &self.host
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// 用户输入的 Hub 地址：可以不写端口，IPv6 可以不带方括号，首尾可以有空白。
    pub fn from_typed(typed: &str) -> Result<Self, InvalidAddress> {
        Self::from_typed_or(typed, DEFAULT_PORT)
    }

    /// 与 [`from_typed`](Self::from_typed) 相同，没有写端口时用 `default_port`。
    pub fn from_typed_or(typed: &str, default_port: u16) -> Result<Self, InvalidAddress> {
        let text = typed.trim();
        // 没有方括号又不止一个冒号：整个是 IPv6 主机，分不出端口。
        let bare =
            if text.matches(':').count() > 1 && !text.starts_with('[') { format!("[{text}]") } else { text.to_owned() };
        // 方括号后面没有端口时，最后一个冒号在地址里面。
        let has_port = bare.rsplit_once(':').is_some_and(|(_, port)| !port.ends_with(']'));
        if has_port { bare.parse() } else { format!("{bare}:{default_port}").parse() }
    }

    /// 给用户看、也能原样输入的写法：缺省端口不写。
    pub fn short_text(&self) -> String {
        self.short_text_or(DEFAULT_PORT)
    }

    /// 与 [`short_text`](Self::short_text) 相同，缺省端口是 `default_port`。
    pub fn short_text_or(&self, default_port: u16) -> String {
        if self.port == default_port { self.host.clone() } else { self.to_string() }
    }

    fn uri(&self) -> Result<Uri, InvalidAddress> {
        format!("http://{self}/").parse().map_err(|_| InvalidAddress)
    }
}

impl FromStr for HostPort {
    type Err = InvalidAddress;

    /// 必须写出端口；IPv6 写作 `[::1]:47800`。
    fn from_str(text: &str) -> Result<Self, InvalidAddress> {
        let (host, port) = text.rsplit_once(':').ok_or(InvalidAddress)?;
        let host = match host.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')) {
            Some(v6) => v6.parse::<std::net::Ipv6Addr>().map_err(|_| InvalidAddress)?.to_string(),
            // 主机名里只有这些字符；其余的（空白、斜杠、`@`、没有方括号的 IPv6）都说明整个写法不对。
            None if !host.is_empty() && host.bytes().all(|c| c.is_ascii_alphanumeric() || b"-._".contains(&c)) => {
                host.to_owned()
            }
            None => return Err(InvalidAddress),
        };
        let port = port.parse().ok().filter(|port| *port > 0).ok_or(InvalidAddress)?;
        Ok(Self { host, port })
    }
}

impl fmt::Display for HostPort {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.host.contains(':') {
            write!(f, "[{}]:{}", self.host, self.port)
        } else {
            write!(f, "{}:{}", self.host, self.port)
        }
    }
}

/// 经网络连接的 Hub：地址与它的证书指纹。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RemoteHubAddress {
    pub address: HostPort,
    pub fingerprint: Fingerprint,
}

impl RemoteHubAddress {
    pub fn parse(address: &str, fingerprint: &str) -> Result<Self, InvalidAddress> {
        Ok(Self { address: address.parse()?, fingerprint: fingerprint.parse()? })
    }
}

/// Hub 在哪里。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HubEndpoint {
    /// 同机的 Hub。
    #[cfg(unix)]
    UnixSocket(std::path::PathBuf),
    /// 同机的 Hub。
    #[cfg(windows)]
    Pipe(HubPipe),
    /// 其他设备上的 Hub，经 TCP 与 TLS。
    Remote(RemoteHubAddress),
}

impl HubEndpoint {
    /// 同机的 Hub。
    #[cfg_attr(unix, expect(unused_variables, reason = "Unix socket 不需要平台适配"))]
    pub fn local(endpoint: &LocalEndpoint, platform: &Platform) -> Self {
        let address = endpoint.as_os_str();
        #[cfg(unix)]
        let endpoint = Self::UnixSocket(address.into());
        #[cfg(windows)]
        let endpoint = Self::Pipe(HubPipe { name: address.to_string_lossy().into(), pipes: platform.pipes.clone() });
        endpoint
    }
}

/// 同机的 Hub 的命名管道。
#[cfg(windows)]
#[derive(Clone)]
pub struct HubPipe {
    pub name: String,
    pub pipes: Arc<dyn crate::platform::PipeConnector>,
}

#[cfg(windows)]
impl PartialEq for HubPipe {
    fn eq(&self, other: &Self) -> bool {
        self.name == other.name
    }
}

#[cfg(windows)]
impl Eq for HubPipe {}

#[cfg(windows)]
impl fmt::Debug for HubPipe {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.name)
    }
}

/// 到 Hub（或 Agent）的字节流。
pub(crate) trait HubIo: AsyncRead + AsyncWrite + Send + Unpin {}
impl<T: AsyncRead + AsyncWrite + Send + Unpin> HubIo for T {}

/// 建立到一个端点的连接。
pub(super) struct Dialer {
    endpoint: HubEndpoint,
    tls: Option<Arc<ClientConfig>>,
}

impl Dialer {
    pub(super) fn new(endpoint: HubEndpoint) -> Self {
        let tls = match &endpoint {
            HubEndpoint::Remote(remote) => Some(tls_config(Trust::Pinned(remote.fingerprint))),
            #[cfg(unix)]
            HubEndpoint::UnixSocket(_) => None,
            #[cfg(windows)]
            HubEndpoint::Pipe(_) => None,
        };
        Self { endpoint, tls }
    }

    pub(super) fn endpoint(&self) -> &HubEndpoint {
        &self.endpoint
    }

    pub(super) async fn dial(&self) -> Result<Box<dyn HubIo>, HubTransportError> {
        match (&self.endpoint, &self.tls) {
            #[cfg(unix)]
            (HubEndpoint::UnixSocket(path), _) => {
                let stream = tokio::net::UnixStream::connect(path).await;
                Ok(Box::new(stream.map_err(|error| HubTransportError::Unreachable(error.kind()))?))
            }
            #[cfg(windows)]
            (HubEndpoint::Pipe(HubPipe { name, pipes }), _) => {
                let connected = tokio::time::timeout(CONNECT_TIMEOUT, pipes.connect(name)).await;
                let connected = connected.map_err(|_| HubTransportError::TimedOut)?;
                Ok(Box::new(connected.map_err(|error| HubTransportError::Unreachable(error.kind()))?))
            }
            (HubEndpoint::Remote(remote), Some(tls)) => Ok(Box::new(open_tls(&remote.address, tls.clone()).await?)),
            (HubEndpoint::Remote(_), None) => unreachable!("a remote endpoint always has a TLS configuration"),
        }
    }
}

/// 看一眼 `address` 出示的证书，返回带着它的指纹的地址。只完成握手，不发送任何请求。
///
/// 看到的指纹未经证实：之后要么由配对的双向证明确认，要么与已经固定的指纹比较。
pub async fn seen_address(address: HostPort, timeout: Duration) -> Result<RemoteHubAddress, HubTransportError> {
    let seen = Arc::new(OnceLock::new());
    let tls = tls_config(Trust::Record(seen.clone()));
    let connected = tokio::time::timeout(timeout, open_tls(&address, tls)).await;
    drop(connected.map_err(|_| HubTransportError::TimedOut)??);
    match seen.get() {
        Some(fingerprint) => Ok(RemoteHubAddress { address, fingerprint: *fingerprint }),
        None => Err(HubTransportError::Malformed("no certificate")),
    }
}

/// 连接到一个固定了证书的地址。
pub(crate) async fn dial_pinned(remote: &RemoteHubAddress) -> Result<Box<dyn HubIo>, HubTransportError> {
    let tls = tls_config(Trust::Pinned(remote.fingerprint));
    Ok(Box::new(open_tls(&remote.address, tls).await?))
}

async fn open_tls(address: &HostPort, config: Arc<ClientConfig>) -> Result<impl HubIo + use<>, HubTransportError> {
    let uri = address.uri().map_err(|_| HubTransportError::Unreachable(io::ErrorKind::InvalidInput))?;
    let mut tcp = HttpConnector::new();
    tcp.set_nodelay(true);
    tcp.set_connect_timeout(Some(CONNECT_TIMEOUT));
    // 对方不声不响地消失（拔网线、睡眠）时，空闲的长连接（服务端流）也能在一分钟内发现。
    tcp.set_keepalive(Some(Duration::from_secs(30)));
    tcp.set_keepalive_interval(Some(Duration::from_secs(10)));
    tcp.set_keepalive_retries(Some(3));
    let stream = tcp.oneshot(uri).await.map_err(|error| HubTransportError::Unreachable(io_kind(&error)))?;
    // 名称不参与校验（见模块说明），也不发给对方。
    let name = ServerName::try_from("amai-hub").expect("a constant DNS name");
    let connected = TlsConnector::from(config).connect(name, stream.into_inner()).await;
    connected.map_err(|error| {
        match error.get_ref().and_then(|inner| inner.downcast_ref::<rustls::Error>()) {
            Some(rustls::Error::InvalidCertificate(_)) => HubTransportError::IdentityMismatch,
            // 对方说的不是 TLS 1.3：不是 Hub。
            Some(_) => HubTransportError::Unreachable(io::ErrorKind::InvalidData),
            None => HubTransportError::Unreachable(error.kind()),
        }
    })
}

/// 握手时怎样看待对方的证书。
#[derive(Debug)]
enum Trust {
    Pinned(Fingerprint),
    /// 接受任何证书，只记下指纹：配对之前看一眼用。
    Record(Arc<OnceLock<Fingerprint>>),
}

fn tls_config(trust: Trust) -> Arc<ClientConfig> {
    // ring 没有抗量子的密钥交换，rustls 因此不再推荐它。换成 aws-lc 要在每个平台上多编译一套 C 代码，先不换。
    #[expect(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let verifier = PinnedCertificate { trust, provider: provider.clone() };
    let mut config = ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .expect("ring supports TLS 1.3")
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_no_client_auth();
    // 恢复的会话不再出示证书，也就不会核对指纹：关掉，让每条连接都核对。
    config.resumption = Resumption::disabled();
    config.enable_sni = false;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Arc::new(config)
}

#[derive(Debug)]
struct PinnedCertificate {
    trust: Trust,
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for PinnedCertificate {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let presented = Fingerprint::of(end_entity);
        let accepted = match &self.trust {
            Trust::Pinned(expected) => presented == *expected,
            Trust::Record(seen) => *seen.get_or_init(|| presented) == presented,
        };
        if accepted {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(CertificateError::ApplicationVerificationFailure.into())
        }
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General("TLS 1.2 is not offered".into()))
    }

    /// 证书是公开的，谁都能拿来出示。对方持有它的私钥，靠的是握手里的这个签名：不能省。
    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        let algorithms = &self.provider.signature_verification_algorithms;
        rustls::crypto::verify_tls13_signature(message, cert, signature, algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PIN: &str = "0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a";

    #[test]
    fn a_remote_address_needs_a_host_a_port_and_a_whole_fingerprint() {
        let named = RemoteHubAddress::parse("hub.local:47800", &format!(" {}\n", PIN.to_uppercase())).unwrap();
        assert_eq!((named.address.host(), named.address.port()), ("hub.local", 47800));
        assert_eq!(named.fingerprint.to_string(), PIN);
        assert_eq!(named.fingerprint.key(), "0a0a0a0a0a0a0a0a");
        let v6 = RemoteHubAddress::parse("[fd00::1]:47800", PIN).unwrap();
        assert_eq!((v6.address.host(), v6.address.to_string().as_str()), ("fd00::1", "[fd00::1]:47800"));
        for address in ["hub.local", "hub.local:", "hub.local:0", "hub.local:70000", ":47800", "fd00::1:47800", ""] {
            assert_eq!(RemoteHubAddress::parse(address, PIN), Err(InvalidAddress), "{address}");
        }
        for bad in ["", &PIN[1..], &format!("{PIN}0"), &"zz".repeat(32)] {
            assert_eq!(RemoteHubAddress::parse("hub.local:1", bad), Err(InvalidAddress), "{bad}");
        }
    }

    #[test]
    fn accepts_addresses_as_people_type_them() {
        for (typed, want) in [
            ("192.168.1.5", "192.168.1.5:47800"),
            (" mac.local ", "mac.local:47800"),
            ("mac.local:9000", "mac.local:9000"),
            ("::1", "[::1]:47800"),
            ("[::1]", "[::1]:47800"),
            ("[fd00::2]:9000", "[fd00::2]:9000"),
        ] {
            assert_eq!(HostPort::from_typed(typed).unwrap().to_string(), want, "{typed}");
        }
        for typed in
            ["", "  ", "https://mac.local", "mac local", "mac.local:0", "mac.local:99999", "me@mac.local", "[]"]
        {
            assert_eq!(HostPort::from_typed(typed), Err(InvalidAddress), "{typed}");
        }
        assert_eq!(HostPort::from_typed("mac.local").unwrap().short_text(), "mac.local");
        assert_eq!(HostPort::from_typed("mac.local:9000").unwrap().short_text(), "mac.local:9000");
    }
}
