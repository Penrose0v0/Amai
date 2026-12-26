//! E29：Rust 按现有契约连接真实的 amai-hub（契约与 Hub 都没有改动）。
//! 用法：hub-client <host:port> <证书指纹> <配对码>
use proto::amai::v1::*;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use connectrpc::client::{ClientConfig, HttpClient};
use p256::ecdsa::{DerSignature, SigningKey, signature::Signer};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, Error, SignatureScheme};
use sha2::{Digest, Sha256};

pub mod proto {
    connectrpc::include_generated!();
}

type Failure = Box<dyn std::error::Error>;

/// 只认指纹对得上的证书；握手签名照常校验（否则拿到证书副本就能冒充）。
#[derive(Debug)]
struct Pinned {
    fingerprint: String,
    provider: Arc<rustls::crypto::CryptoProvider>,
}

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(&self, cert: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, Error> {
        if hex::encode(Sha256::digest(cert)) == self.fingerprint { Ok(ServerCertVerified::assertion()) } else { Err(Error::General("hub identity mismatch".into())) }
    }
    fn verify_tls12_signature(&self, _: &[u8], _: &CertificateDer<'_>, _: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> {
        Err(Error::General("TLS 1.3 only".into()))
    }
    fn verify_tls13_signature(&self, message: &[u8], cert: &CertificateDer<'_>, signature: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> {
        rustls::crypto::verify_tls13_signature(message, cert, signature, &self.provider.signature_verification_algorithms)
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

fn connect(address: &str, fingerprint: &str, token: Option<&str>) -> Result<(HttpClient, ClientConfig), Failure> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let tls = rustls::ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(Pinned { fingerprint: fingerprint.into(), provider }))
        .with_no_client_auth();
    let mut config = ClientConfig::new(format!("https://{address}").parse()?).with_default_header("amai-protocol-version", "1");
    if let Some(token) = token {
        config = config.with_default_header("authorization", format!("Bearer {token}"));
    }
    Ok((HttpClient::with_tls(Arc::new(tls)), config))
}

fn session(address: &str, fingerprint: &str) -> Result<SessionServiceClient<HttpClient>, Failure> {
    let (http, config) = connect(address, fingerprint, None)?;
    Ok(SessionServiceClient::new(http, config))
}

fn batch(seq: i64) -> SealedBatch {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    SealedBatch {
        batch_id: format!("{:08x}-0000-7000-8000-{seq:012x}", now.as_secs()),
        time: Some(DeviceTime { wall_time: Some(buffa_types::google::protobuf::Timestamp { seconds: now.as_secs() as i64, nanos: 0, ..Default::default() }).into(), ..Default::default() }).into(),
        trigger: Some(Trigger { kind: "appSwitch".into(), ..Default::default() }).into(),
        redaction_version: 2,
        l4_rules_version: "rules-2".into(),
        modality: sealed_batch::Modality::MODALITY_SCREEN.into(),
        surfaces: vec![Surface {
            surface_id: format!("{:08x}-0000-7000-9000-{seq:012x}", now.as_secs()),
            scope: surface::Scope::SCOPE_WINDOW.into(),
            app: Some(AppIdentity { platform: "windows".into(), app_id: "Contoso.Notes.exe".into(), name: "Contoso Notes".into(), ..Default::default() }).into(),
            window_title: Some("E29 合成窗口".into()),
            is_focused: true,
            secure_fields_checked: true,
            text: Some(TextContent {
                state: text_content::State::STATE_FRESH.into(),
                blocks: vec![TextBlock { text: format!("来自 Rust 的第 {seq} 行"), ..Default::default() }],
                ..Default::default()
            }).into(),
            ..Default::default()
        }],
        ..Default::default()
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Failure> {
    let args: Vec<String> = std::env::args().collect();
    let (address, fingerprint, code) = (&args[1], &args[2], &args[3]);

    let wrong = session(address, &"0".repeat(64))?.hello(HelloRequest { protocol_version: 1, ..Default::default() }).await;
    println!("wrong-fingerprint rejected={}", wrong.is_err());

    let sessions = session(address, fingerprint)?;
    let hello = sessions.hello(HelloRequest { protocol_version: 1, platform: "windows".into(), client_name: "e29".into(), redaction_version: 2, l4_rules_version: "rules-2".into(), ..Default::default() }).await?.into_owned();
    println!("hello protocol={} rules={}", hello.protocol_version, hello.l4_rules_version);

    let key = SigningKey::random(&mut rand_core::OsRng);
    let paired = sessions.pair(PairRequest { pairing_code: code.clone(), device_public_key: key.verifying_key().to_encoded_point(false).as_bytes().to_vec(), device_name: "E29".into(), platform: "windows".into(), ..Default::default() }).await?.into_owned();
    let challenge = sessions.create_challenge(CreateChallengeRequest { device_id: paired.device_id.clone(), ..Default::default() }).await?.into_owned();
    let signature: DerSignature = key.sign(&challenge.nonce);
    let login = sessions.login(LoginRequest { device_id: paired.device_id.clone(), nonce: challenge.nonce, signature: signature.as_bytes().to_vec(), ..Default::default() }).await?.into_owned();
    println!("paired={} roles={:?} token-ttl={}", paired.device_id.starts_with("dev-"), paired.roles, login.expires_in_seconds);

    let (http, config) = connect(address, fingerprint, Some(&login.access_token))?;
    let ingest = IngestServiceClient::new(http, config);
    for (attempt, seqs) in [("first", 1..=3), ("replay", 1..=3)] {
        let records = seqs.map(|seq| StreamRecord { seq, body: Some(stream_record::Body::Batch(Box::new(batch(seq)))), ..Default::default() }).collect();
        let reply = ingest.submit(SubmitRequest { stream_id: "e29-rust".into(), records, ..Default::default() }).await?.into_owned();
        println!("submit {attempt}: {:?} ack={}", reply.results.iter().map(|r| (r.seq, format!("{:?}", r.disposition), r.reason.clone())).collect::<Vec<_>>(), reply.contiguous_ack);
    }
    Ok(())
}
