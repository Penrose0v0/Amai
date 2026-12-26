//! Hub 上的设置与状态里，Node 自己要用的部分。其余的由界面直接向 Hub 读取。

use std::sync::Arc;

use amai_contract::hub;
use tokio::sync::watch;

use super::client::HubClient;
use super::errors::{HubError, HubTransportError};
use super::ready_sync::{Step, SyncError};
use crate::preferences::{ImagePolicy, PreferenceStore};

/// 每次 Hub 就绪、以及它的设置变了之后重读。
pub struct SettingsMirror {
    hub: HubClient,
    preferences: Arc<dyn PreferenceStore>,
    images: ImagePolicy,
    generation: watch::Sender<Option<hub::MemoryGenerationStatus>>,
}

impl SettingsMirror {
    pub const STEP: &str = "settings-mirror";

    pub fn new(hub: HubClient, preferences: Arc<dyn PreferenceStore>, images: ImagePolicy) -> Self {
        Self { hub, preferences, images, generation: watch::Sender::default() }
    }

    pub fn step(self: &Arc<Self>) -> Step {
        let mirror = self.clone();
        Step::new(Self::STEP, move || {
            let mirror = mirror.clone();
            async move { mirror.refresh().await }
        })
    }

    pub async fn refresh(&self) -> Result<(), SyncError> {
        // 读到的先用上：其中一个失败不影响另一个。
        let (settings, status) = tokio::join!(self.read_settings(), self.read_status());
        settings.and(status)
    }

    /// 要不要保存画面。连不上 Hub 时沿用最近一次知道的。
    pub fn stores_images(&self) -> bool {
        self.images.stores_images(&*self.preferences)
    }

    /// 记忆生成的状态。还没有读到、或 Hub 不可用时是 `None`。
    pub fn generation(&self) -> watch::Receiver<Option<hub::MemoryGenerationStatus>> {
        self.generation.subscribe()
    }

    /// Hub 不可用了：读到过的状态不再是现在的。
    pub fn hub_gone(&self) {
        self.publish(None);
    }

    async fn read_settings(&self) -> Result<(), SyncError> {
        let settings = self.hub.service(hub::SettingsServiceClient::new);
        let reply = settings.get_settings(hub::GetSettingsRequest::default()).await.map_err(HubError::from)?;
        let settings = reply.into_owned().settings.into_option();
        let settings = settings.ok_or(HubError::Transport(HubTransportError::Malformed("settings")))?;
        self.images.update(&*self.preferences, settings.stores_images)?;
        Ok(())
    }

    async fn read_status(&self) -> Result<(), SyncError> {
        let status = self.hub.service(hub::StatusServiceClient::new);
        let reply = status.get_status(hub::GetStatusRequest::default()).await.map_err(HubError::from)?;
        self.publish(reply.into_owned().memory_generation.into_option());
        Ok(())
    }

    fn publish(&self, status: Option<hub::MemoryGenerationStatus>) {
        self.generation.send_if_modified(|current| {
            let changed = *current != status;
            *current = status;
            changed
        });
    }
}
