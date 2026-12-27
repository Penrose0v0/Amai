//! 双方证明自己知道验证码的计算（pairing.proto）。Hub 一侧是 `src/hub/internal/auth/pairing_requests.go`，
//! 两边用同一份向量核对：`src/proto/conformance/pairing/proofs.json`。

use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};

use crate::hub::auth::PairingCode;
use crate::hub::endpoint::Fingerprint;

const ITERATIONS: u32 = 200_000;

/// 这一次配对双方都看到的内容。任何一项不同，证明就对不上。
pub(crate) struct Transcript {
    /// 这台设备在连接上看到的证书。
    pub(crate) hub: Fingerprint,
    pub(crate) device_public_key: Vec<u8>,
    pub(crate) request_id: String,
    pub(crate) device_nonce: Vec<u8>,
    pub(crate) hub_nonce: Vec<u8>,
}

impl Transcript {
    fn digest(&self) -> [u8; 32] {
        let parts: [&[u8]; 6] = [
            b"amai-pair-v1",
            self.hub.as_bytes(),
            &self.device_public_key,
            self.request_id.as_bytes(),
            &self.device_nonce,
            &self.hub_nonce,
        ];
        let mut hash = Sha256::new();
        for part in parts {
            // 每项之前写长度，否则相邻两项之间挪动字节得到同样的结果。
            hash.update(u32::try_from(part.len()).expect("a short field").to_be_bytes());
            hash.update(part);
        }
        hash.finalize().into()
    }
}

pub(crate) struct PairingProof(Hmac<Sha256>);

impl PairingProof {
    /// 从验证码推导密钥。故意很慢（几十毫秒）：验证码只有 40 位，截获证明的人要逐个试。
    pub(crate) fn derive(code: &PairingCode, transcript: &Transcript) -> Self {
        let mut key = [0; 32];
        pbkdf2::pbkdf2_hmac::<Sha256>(normalize(code.as_str()).as_bytes(), &transcript.digest(), ITERATIONS, &mut key);
        Self(Hmac::new_from_slice(&key).expect("HMAC accepts keys of any length"))
    }

    /// 交给 Hub 的证明。
    pub(crate) fn device(&self) -> [u8; 32] {
        self.0.clone().chain_update(b"amai-pair-v1 device").finalize().into_bytes().into()
    }

    /// 对方该给出的证明，由替身给出。
    #[cfg(feature = "testing")]
    pub(crate) fn hub(&self, device_id: &str) -> [u8; 32] {
        self.0.clone().chain_update(b"amai-pair-v1 hub\0").chain_update(device_id).finalize().into_bytes().into()
    }

    /// Hub 的证明：它也知道验证码，并且登记的就是这个设备标识。比较的时间与内容无关。
    pub(crate) fn verifies_hub(&self, proof: &[u8], device_id: &str) -> bool {
        let expected = self.0.clone().chain_update(b"amai-pair-v1 hub\0").chain_update(device_id);
        expected.verify_slice(proof).is_ok()
    }
}

/// 验证码的规范形式：去掉空白与 `-`，大写，O 当作 0，I 与 L 当作 1。
fn normalize(code: &str) -> String {
    code.chars()
        .filter(|c| !c.is_whitespace() && *c != '-')
        .flat_map(char::to_uppercase)
        .map(|c| match c {
            'O' => '0',
            'I' | 'L' => '1',
            c => c,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Vector {
        code: String,
        hub_fingerprint: String,
        device_public_key: String,
        #[serde(rename = "requestID")]
        request_id: String,
        device_nonce: String,
        hub_nonce: String,
        #[serde(rename = "deviceID")]
        device_id: String,
        transcript: String,
        device_proof: String,
        hub_proof: String,
    }

    impl Vector {
        fn shared() -> Self {
            let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../proto/conformance/pairing/proofs.json");
            serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
        }

        fn transcript(&self) -> Transcript {
            Transcript {
                hub: self.hub_fingerprint.parse().unwrap(),
                device_public_key: hex::decode(&self.device_public_key).unwrap(),
                request_id: self.request_id.clone(),
                device_nonce: hex::decode(&self.device_nonce).unwrap(),
                hub_nonce: hex::decode(&self.hub_nonce).unwrap(),
            }
        }
    }

    #[test]
    fn matches_the_vector_shared_with_the_hub() {
        let vector = Vector::shared();
        assert_eq!(hex::encode(vector.transcript().digest()), vector.transcript);
        let proof = PairingProof::derive(&PairingCode::new(&vector.code), &vector.transcript());
        assert_eq!(hex::encode(proof.device()), vector.device_proof);
        let hub = hex::decode(&vector.hub_proof).unwrap();
        assert!(proof.verifies_hub(&hub, &vector.device_id));
        assert!(!proof.verifies_hub(&hub, &format!("{}x", vector.device_id)));
        assert!(!proof.verifies_hub(b"", &vector.device_id));
        assert!(!proof.verifies_hub(&proof.device(), &vector.device_id));
    }

    /// 有人在中间转发时，验证码是对的，看到的证书是另一张。
    #[test]
    fn another_certificate_or_code_changes_the_proof() {
        let vector = Vector::shared();
        let code = PairingCode::new(&vector.code);
        let elsewhere = Transcript { hub: Fingerprint::of(b"another certificate"), ..vector.transcript() };
        assert_ne!(hex::encode(PairingProof::derive(&code, &elsewhere).device()), vector.device_proof);
        let wrong = PairingProof::derive(&PairingCode::new("K7QM-3XP1"), &vector.transcript());
        assert_ne!(hex::encode(wrong.device()), vector.device_proof);
    }

    #[test]
    fn codes_are_read_as_people_type_them() {
        assert_eq!(normalize(" k7qm-3xpd\n"), "K7QM3XPD");
        assert_eq!(normalize("Oo iI lL"), "001111");
    }
}
