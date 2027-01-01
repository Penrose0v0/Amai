//! 这台设备在一个 Hub 上的身份：设备标识与 P-256 私钥，存在系统的凭据存储里。

use std::sync::Arc;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use p256::ecdsa::signature::Signer;
use p256::ecdsa::{Signature, SigningKey};
use rand::TryRngCore;
use rand::rngs::OsRng;
use serde::{Deserialize, Serialize};

use super::errors::HubAuthError;
use crate::platform::SecretStore;

/// 设备密钥。登记给 Hub 的是公钥，私钥只在这台设备上。
#[derive(Clone, PartialEq, Eq)]
pub struct DeviceKey(SigningKey);

impl DeviceKey {
    pub fn generate() -> Self {
        loop {
            // 0 与超出曲线阶的取值不是合法的私钥，概率可以忽略；遇到就再取一次。
            if let Ok(key) = SigningKey::from_slice(&random::<32>()) {
                return Self(key);
            }
        }
    }

    /// X9.63 未压缩格式，65 字节。
    pub fn public_key(&self) -> Vec<u8> {
        self.0.verifying_key().to_encoded_point(false).as_bytes().to_vec()
    }

    /// 对 `message` 的 SHA-256 的签名，DER 编码。
    pub(super) fn sign(&self, message: &[u8]) -> Vec<u8> {
        let signature: Signature = self.0.sign(message);
        signature.to_der().as_bytes().to_vec()
    }
}

impl std::fmt::Debug for DeviceKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("DeviceKey(…)")
    }
}

/// 系统的随机数。取不到时无法安全地继续（之后的密钥与证明都靠它），直接中止。
pub(crate) fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    OsRng.try_fill_bytes(&mut bytes).expect("the system random number generator");
    bytes
}

/// 配对之后的身份。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeviceIdentity {
    pub device_id: String,
    pub key: DeviceKey,
}

/// 凭据存储里的格式。两个平台、新旧两个版本的应用读写同一份，不能改。
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Stored {
    device_id: String,
    /// 私钥的 32 字节标量，标准 Base64。
    private_key: String,
}

impl DeviceIdentity {
    fn to_stored(&self) -> Vec<u8> {
        let private_key = BASE64.encode(self.key.0.to_bytes());
        serde_json::to_vec(&Stored { device_id: self.device_id.clone(), private_key }).expect("two strings as JSON")
    }

    fn from_stored(bytes: &[u8]) -> Option<Self> {
        let stored: Stored = serde_json::from_slice(bytes).ok()?;
        let key = SigningKey::from_slice(&BASE64.decode(stored.private_key).ok()?).ok()?;
        (!stored.device_id.is_empty()).then_some(Self { device_id: stored.device_id, key: DeviceKey(key) })
    }
}

/// 一个 Hub 的设备身份存在哪里。
///
/// `account` 区分不同的 Hub：同机的是 socket 路径，其他设备上的是证书指纹。
#[derive(Clone)]
pub struct DeviceKeyStore {
    secrets: Arc<dyn SecretStore>,
    service: String,
    account: String,
    /// 只认这一台设备的身份。
    device_id: Option<String>,
}

impl DeviceKeyStore {
    pub fn new(secrets: Arc<dyn SecretStore>, service: impl Into<String>, account: impl Into<String>) -> Self {
        Self { secrets, service: service.into(), account: account.into(), device_id: None }
    }

    /// 只认 `device_id` 的身份，换成了别的就当作没有配对过。
    ///
    /// 重新配对得到的身份存在同一个地方，而应用重新启动之前仍以原来的设备运行。它要是用上新的身份，就会把没有送到的记录
    /// 传上去：那要用户先确认（ADR-0026 第 4 条）。
    pub fn only_for(mut self, device_id: &str) -> Self {
        self.device_id = Some(device_id.to_owned());
        self
    }

    /// 没有配对过时是 `None`。
    pub async fn load(&self) -> Result<Option<DeviceIdentity>, HubAuthError> {
        let stored = self.blocking(|store| store.secrets.get(&store.service, &store.account)).await?;
        let Some(bytes) = stored else { return Ok(None) };
        // 读得到却认不出来时报错，不当作没有配对过：那样会丢掉它、另配一台新设备。
        let identity = DeviceIdentity::from_stored(&bytes)
            .ok_or_else(|| HubAuthError::KeyStore("the stored device identity is not readable".into()))?;
        let is_expected = self.device_id.as_ref().is_none_or(|expected| *expected == identity.device_id);
        Ok(is_expected.then_some(identity))
    }

    pub async fn save(&self, identity: &DeviceIdentity) -> Result<(), HubAuthError> {
        let stored = identity.to_stored();
        self.blocking(move |store| store.secrets.set(&store.service, &store.account, &stored)).await
    }

    pub async fn delete(&self) -> Result<(), HubAuthError> {
        self.blocking(|store| store.secrets.delete(&store.service, &store.account)).await
    }

    /// 系统的凭据存储会阻塞（可能在等用户解锁），不在异步任务里直接调用。
    async fn blocking<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Self) -> Result<T, crate::platform::SecretStoreError> + Send + 'static,
    ) -> Result<T, HubAuthError> {
        let store = self.clone();
        match tokio::task::spawn_blocking(move || work(&store)).await {
            Ok(result) => result.map_err(|error| HubAuthError::KeyStore(error.0)),
            Err(_) => Err(HubAuthError::KeyStore("the credential store call did not finish".into())),
        }
    }
}

impl std::fmt::Debug for DeviceKeyStore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DeviceKeyStore").field("service", &self.service).finish_non_exhaustive()
    }
}

#[cfg(test)]
mod tests {
    use p256::ecdsa::VerifyingKey;
    use p256::ecdsa::signature::Verifier;

    use super::*;

    /// 由 Swift 的 `KeychainDeviceKeyStore`（CryptoKit 的 `rawRepresentation` 与 `JSONEncoder`）写出的一份合成身份，
    /// 以及它的公钥（`x963Representation`）。斜杠被转义是 Foundation 的缺省写法。
    const WRITTEN_BY_SWIFT: &str = include_str!("testdata/swift-device-identity.json");
    const ITS_PUBLIC_KEY: &str = include_str!("testdata/swift-device-identity.pub");

    #[test]
    fn reads_what_the_swift_app_stored() {
        let identity = DeviceIdentity::from_stored(WRITTEN_BY_SWIFT.trim().as_bytes()).unwrap();
        assert_eq!(identity.device_id, "dev-swift-1");
        assert_eq!(hex::encode(identity.key.public_key()), ITS_PUBLIC_KEY.trim());
    }

    /// Swift 的 `JSONDecoder` 只认这两个键，私钥是带填充的标准 Base64。
    #[test]
    fn writes_what_the_swift_app_reads() {
        let identity = DeviceIdentity { device_id: "dev-1".into(), key: DeviceKey::generate() };
        let stored: serde_json::Value = serde_json::from_slice(&identity.to_stored()).unwrap();
        assert_eq!(stored.as_object().unwrap().len(), 2);
        assert_eq!(stored["deviceId"], "dev-1");
        assert_eq!(BASE64.decode(stored["privateKey"].as_str().unwrap()).unwrap().len(), 32);
        assert_eq!(DeviceIdentity::from_stored(&identity.to_stored()), Some(identity));
    }

    #[test]
    fn an_unreadable_identity_is_not_an_identity() {
        for bytes in [
            &b""[..],
            b"{}",
            br#"{"deviceId":"dev-1","privateKey":"AAAA"}"#,
            br#"{"deviceId":"","privateKey":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="}"#,
        ] {
            assert!(DeviceIdentity::from_stored(bytes).is_none());
        }
    }

    #[test]
    fn signatures_verify_with_the_registered_public_key() {
        let key = DeviceKey::generate();
        let public = VerifyingKey::from_sec1_bytes(&key.public_key()).unwrap();
        assert_eq!(key.public_key().len(), 65);
        let signature = Signature::from_der(&key.sign(b"nonce")).unwrap();
        assert!(public.verify(b"nonce", &signature).is_ok());
        assert!(public.verify(b"another", &signature).is_err());
    }

    #[test]
    fn debug_output_has_no_key() {
        let identity = DeviceIdentity { device_id: "dev-1".into(), key: DeviceKey::generate() };
        let text = format!("{identity:?}");
        assert_eq!(text, r#"DeviceIdentity { device_id: "dev-1", key: DeviceKey(…) }"#);
    }
}
