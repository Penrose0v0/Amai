//! 出示自签证书的 TLS 1.3 服务端。证书是测试里现生成的。

use std::sync::Arc;

use amai_node_core::hub::endpoint::{Fingerprint, HostPort};
use rustls::ServerConfig;
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer};
use rustls::sign::{CertifiedKey, SingleCertAndKey};
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::TlsAcceptor;
use tokio_rustls::server::TlsStream;

pub struct Identity {
    pub certificate: CertificateDer<'static>,
    key: PrivatePkcs8KeyDer<'static>,
}

impl Identity {
    pub fn generate() -> Self {
        let made = rcgen::generate_simple_self_signed(["amai-hub".to_owned()]).unwrap();
        Self { certificate: made.cert.der().clone(), key: made.signing_key.serialize_der().into() }
    }

    pub fn fingerprint(&self) -> Fingerprint {
        Fingerprint::of(&self.certificate)
    }

    /// 拿着别人的证书、用自己的私钥：证书是公开的，谁都能拿来出示。
    pub fn claiming(self, other: &Self) -> Self {
        Self { certificate: other.certificate.clone(), ..self }
    }
}

pub struct TlsListener {
    listener: TcpListener,
    acceptor: TlsAcceptor,
}

impl TlsListener {
    pub async fn bind(identity: Identity) -> Self {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        Self { listener, acceptor: acceptor(identity) }
    }

    /// 之后的连接换用另一个身份。
    pub fn become_another(&mut self, identity: Identity) {
        self.acceptor = acceptor(identity);
    }

    pub fn address(&self) -> HostPort {
        self.listener.local_addr().unwrap().to_string().parse().unwrap()
    }

    /// 接受一条连接，完成握手。
    pub async fn accept(&self) -> std::io::Result<TlsStream<TcpStream>> {
        let (stream, _) = self.listener.accept().await?;
        self.acceptor.accept(stream).await
    }
}

fn acceptor(identity: Identity) -> TlsAcceptor {
    #[expect(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let key = provider.key_provider.load_private_key(identity.key.into()).unwrap();
    let certified = SingleCertAndKey::from(CertifiedKey::new(vec![identity.certificate], key));
    let config = ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .unwrap()
        .with_no_client_auth()
        .with_cert_resolver(Arc::new(certified));
    Arc::new(config).into()
}
