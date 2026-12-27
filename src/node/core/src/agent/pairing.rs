//! 把这台设备与另一台机器上的 Agent 配对（docs/api.md「配对」）：请求 → 那台机器显示 8 位码 → 用户在这里输入。
//!
//! 双方的证明与 Hub 的设备配对相同（ADR-0027），公钥的位置上是令牌的散列：令牌由这台设备生成，Agent 只存散列。
//! 证明绑着这台设备看到的证书，所以中间有人时会失败；完成之前得到的一切都未经证实，不保存。

use std::time::{Duration, Instant};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use http::Method;
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};

use super::client::{AgentClient, segment};
use super::endpoint::{AgentEndpoint, AgentError, DEFAULT_PORT, Token};
use super::types::decode;
use crate::hub::auth::PairingCode;
use crate::hub::endpoint::{HostPort, RemoteHubAddress, seen_address};
use crate::hub::keys::random;
use crate::hub::pairing::{PairingProof, Transcript};

const LOOK_TIMEOUT: Duration = Duration::from_secs(10);

/// 配对成功之后由调用方保存的。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Paired {
    /// 地址，带着确认过的证书指纹。
    pub address: RemoteHubAddress,
    pub token: Token,
    /// Agent 给这台设备的编号，取消配对时用。
    pub client: String,
}

/// 等着用户输入验证码的一次配对。
pub struct Pairing {
    client: AgentClient,
    address: RemoteHubAddress,
    token: Token,
    id: String,
    own_nonce: [u8; 32],
    their_nonce: Vec<u8>,
    expires_at: Instant,
}

impl Pairing {
    /// 向用户输入的地址请求配对。
    pub async fn request(typed: &str, device_name: &str) -> Result<Self, AgentError> {
        #[derive(Deserialize)]
        struct Offer {
            id: String,
            nonce: String,
            expires_in: u32,
        }
        let address = HostPort::from_typed_or(typed, DEFAULT_PORT).map_err(|_| AgentError::InvalidAddress)?;
        let address = seen_address(address, LOOK_TIMEOUT).await?;
        let token = Token::new(hex::encode(random::<32>()));
        let own_nonce = random();
        let endpoint = AgentEndpoint::Remote { address: address.clone(), token: Token::new("") };
        let client = AgentClient::new(endpoint);
        let request = json!({
            "name": device_name, "token_sha256": hex::encode(digest(&token)), "nonce": BASE64.encode(own_nonce),
        });
        let offer: Offer = decode("pairing", &client.call(Method::POST, "/v1/pair", Some(&request)).await?)?;
        let their_nonce = BASE64.decode(offer.nonce).map_err(|_| AgentError::Malformed("pairing"))?;
        let expires_at = Instant::now() + Duration::from_secs(offer.expires_in.into());
        Ok(Self { client, address, token, id: offer.id, own_nonce, their_nonce, expires_at })
    }

    pub fn expires_at(&self) -> Instant {
        self.expires_at
    }

    /// 用户输入了验证码。不对时是 [`AgentError::WrongCode`]，次数没有用完还可以再试。
    pub async fn complete(&self, code: PairingCode) -> Result<Paired, AgentError> {
        #[derive(Deserialize)]
        struct Reply {
            client: String,
            proof: String,
        }
        let transcript = Transcript {
            hub: self.address.fingerprint,
            device_public_key: digest(&self.token).to_vec(),
            request_id: self.id.clone(),
            device_nonce: self.own_nonce.to_vec(),
            hub_nonce: self.their_nonce.clone(),
        };
        // 推导密钥要做二十万次迭代，不占着异步任务的线程。
        let derived = tokio::task::spawn_blocking(move || PairingProof::derive(&code, &transcript)).await;
        let proof = derived.map_err(|_| AgentError::NotVerified)?;
        let path = format!("/v1/pair/{}", segment(&self.id)?);
        let request = json!({ "proof": BASE64.encode(proof.device()) });
        let reply: Reply = decode("pairing", &self.client.call(Method::POST, &path, Some(&request)).await?)?;
        let theirs = BASE64.decode(reply.proof).map_err(|_| AgentError::Malformed("pairing"))?;
        if !proof.verifies_hub(&theirs, &reply.client) {
            return Err(AgentError::NotVerified);
        }
        Ok(Paired { address: self.address.clone(), token: self.token.clone(), client: reply.client })
    }
}

fn digest(token: &Token) -> [u8; 32] {
    Sha256::digest(token.as_str()).into()
}
