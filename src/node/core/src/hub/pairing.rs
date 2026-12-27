//! 把这台设备连接到另一台设备上的 Hub（ADR-0027）：请求 → 等已配对的设备确认 → 输入它显示的验证码 → 完成。
//!
//! 第一次连接时不知道该信任哪张证书：先看一眼，之后的请求都固定它，再由验证码的双向证明确认它就是用户要连接的 Hub。
//! 有人在中间转发时，两边看到的证书不同，证明对不上。证明通过之前得到的一切（包括 Hub 的名称）都未经证实，不保存。
//!
//! - [`PairingAttempt`]：协议本身。
//! - [`HubJoin`]：界面用的流程。
//! - [`PairingRequestWatcher`]：另一侧，已配对的设备发现有新设备在请求。

mod join;
mod proof;
mod requests;

use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub::{
    CompletePairingRequest, GetPairingRequestRequest, PairingServiceClient, PairingState, RequestPairingRequest,
};

pub use join::{HubJoin, JoinContext};
pub use requests::{PairingPrompt, PairingRequestWatcher};

use super::auth::{DeviceDescription, NoAuthenticator, PairingCode};
use super::client::HubClient;
use super::endpoint::{HubEndpoint, RemoteHubAddress};
use super::errors::{HubError, HubTransportError};
use super::keys::{DeviceIdentity, DeviceKey, random};
pub(crate) use proof::{PairingProof, Transcript};

const TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum PairingError {
    /// 验证码不对。次数用完（0）后请求作废。
    #[error("wrong code, {attempts_left} attempts left")]
    WrongCode { attempts_left: u32 },
    /// Hub 接受了验证码，却证明不了自己也知道它：不是用户要连接的 Hub。
    #[error("the hub could not prove its identity")]
    HubNotVerified,
    #[error(transparent)]
    Hub(#[from] HubError),
}

/// 在这台设备上发起的一次配对。
pub struct PairingAttempt {
    hub: HubClient,
    address: RemoteHubAddress,
    hub_name: String,
    key: DeviceKey,
    request_id: String,
    device_nonce: [u8; 32],
    hub_nonce: Vec<u8>,
}

impl PairingAttempt {
    /// 向 `address` 上的 Hub 请求配对。指纹是刚看到的（[`seen_address`](super::endpoint::seen_address)），
    /// 之后的每条连接都固定它。
    pub async fn request(address: RemoteHubAddress, device: &DeviceDescription) -> Result<Self, HubError> {
        let hub = HubClient::new(HubEndpoint::Remote(address.clone()), Arc::new(NoAuthenticator)).with_timeout(TIMEOUT);
        let key = DeviceKey::generate();
        let device_nonce = random();
        let request = RequestPairingRequest {
            device_name: device.name.clone(),
            platform: device.platform.into(),
            device_public_key: key.public_key(),
            device_nonce: device_nonce.to_vec(),
            ..Default::default()
        };
        let offer = hub.service(PairingServiceClient::new).request_pairing(request).await?.into_owned();
        Ok(Self {
            hub,
            address,
            hub_name: offer.hub_name,
            key,
            request_id: offer.request_id,
            device_nonce,
            hub_nonce: offer.hub_nonce,
        })
    }

    pub fn address(&self) -> &RemoteHubAddress {
        &self.address
    }

    /// Hub 自报的名称，没有报时用地址。只用来显示。
    pub fn hub_name(&self) -> &str {
        match self.hub_name.trim() {
            "" => self.address.address.host(),
            name => name,
        }
    }

    /// 请求现在的状态。不认识的取值按过期处理。
    pub async fn state(&self) -> Result<PairingState, HubError> {
        let request = GetPairingRequestRequest { request_id: self.request_id.clone(), ..Default::default() };
        let reply = self.hub.service(PairingServiceClient::new).get_pairing_request(request).await?.into_owned();
        Ok(known(reply.state.as_known()))
    }

    /// 用户输入了验证码。成功时返回这台设备的身份，由调用方保存。
    pub async fn complete(&self, code: PairingCode) -> Result<DeviceIdentity, PairingError> {
        let transcript = Transcript {
            hub: self.address.fingerprint,
            device_public_key: self.key.public_key(),
            request_id: self.request_id.clone(),
            device_nonce: self.device_nonce.to_vec(),
            hub_nonce: self.hub_nonce.clone(),
        };
        // 推导密钥要做二十万次迭代，不占着异步任务的线程。
        let derived = tokio::task::spawn_blocking(move || PairingProof::derive(&code, &transcript)).await;
        let proof = derived.map_err(|_| HubError::from(HubTransportError::Closed))?;
        let request = CompletePairingRequest {
            request_id: self.request_id.clone(),
            device_proof: proof.device().to_vec(),
            ..Default::default()
        };
        let service = self.hub.service(PairingServiceClient::new);
        let reply = service.complete_pairing(request).await.map_err(HubError::from)?.into_owned();
        if !reply.accepted {
            return Err(PairingError::WrongCode { attempts_left: u32::try_from(reply.attempts_left).unwrap_or(0) });
        }
        // 设备标识会用在请求的路径与本机的目录名里：只接受普通的标识字符。
        let plain = !reply.device_id.is_empty()
            && reply.device_id.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_');
        if !plain || !proof.verifies_hub(&reply.hub_proof, &reply.device_id) {
            return Err(PairingError::HubNotVerified);
        }
        Ok(DeviceIdentity { device_id: reply.device_id, key: self.key.clone() })
    }
}

impl std::fmt::Debug for PairingAttempt {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PairingAttempt").finish_non_exhaustive()
    }
}

fn known(state: Option<PairingState>) -> PairingState {
    match state {
        None | Some(PairingState::PAIRING_STATE_UNSPECIFIED) => PairingState::PAIRING_STATE_EXPIRED,
        Some(state) => state,
    }
}
