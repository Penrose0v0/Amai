//! 集成测试与 `amai-node-probe` 用的部分：隔离启动的真实 Hub、只在内存里的凭据存储、合成的感知数据。

mod isolated;

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use amai_contract::hub::{
    AppIdentity, DeviceTime, SealedBatch, Surface, TextBlock, TextContent, Trigger, sealed_batch, surface, text_content,
};
use buffa_types::Timestamp;

pub use isolated::{HUB_BINARY, Invitation, IsolatedHub};

use crate::platform::{SecretStore, SecretStoreError};

type SecretItems = HashMap<(String, String), Vec<u8>>;

/// 只在内存里的凭据存储。
#[derive(Clone, Default)]
pub struct MemorySecrets(Arc<Mutex<SecretItems>>);

impl MemorySecrets {
    /// 存着的那一项；没有时是 `None`。
    pub fn only(&self) -> Option<Vec<u8>> {
        let items = self.0.lock().unwrap();
        assert!(items.len() <= 1);
        items.values().next().cloned()
    }
}

impl SecretStore for MemorySecrets {
    fn get(&self, service: &str, account: &str) -> Result<Option<Vec<u8>>, SecretStoreError> {
        Ok(self.0.lock().unwrap().get(&(service.into(), account.into())).cloned())
    }

    fn set(&self, service: &str, account: &str, secret: &[u8]) -> Result<(), SecretStoreError> {
        self.0.lock().unwrap().insert((service.into(), account.into()), secret.into());
        Ok(())
    }

    fn delete(&self, service: &str, account: &str) -> Result<(), SecretStoreError> {
        self.0.lock().unwrap().remove(&(service.into(), account.into()));
        Ok(())
    }
}

/// 一个合成的批次：一个窗口，一行文字。`device` 区分来自哪台设备（批次标识在一个 Hub 上全局唯一）。
pub fn synthetic_batch(device: u32, seq: i64) -> SealedBatch {
    let app = AppIdentity {
        platform: "macos".into(),
        app_id: "com.example.notes".into(),
        name: "Example Notes".into(),
        ..Default::default()
    };
    let text = TextContent {
        state: text_content::State::STATE_FRESH.into(),
        blocks: vec![TextBlock { text: format!("合成的第 {seq} 行"), ..Default::default() }],
        ..Default::default()
    };
    let window = Surface {
        surface_id: format!("{device:08x}-0000-7000-9000-{seq:012x}"),
        scope: surface::Scope::SCOPE_WINDOW.into(),
        app: Some(app).into(),
        window_title: Some("合成窗口".into()),
        is_focused: true,
        secure_fields_checked: true,
        text: Some(text).into(),
        ..Default::default()
    };
    let time =
        DeviceTime { wall_time: Some(Timestamp::from_unix(1_800_000_000 + seq, 0)).into(), ..Default::default() };
    SealedBatch {
        batch_id: format!("{device:08x}-0000-7000-8000-{seq:012x}"),
        time: Some(time).into(),
        trigger: Some(Trigger { kind: "appSwitch".into(), ..Default::default() }).into(),
        redaction_version: 2,
        l4_rules_version: "rules-2".into(),
        modality: sealed_batch::Modality::MODALITY_SCREEN.into(),
        surfaces: vec![window],
        ..Default::default()
    }
}
