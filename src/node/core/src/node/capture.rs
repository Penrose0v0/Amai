//! 采集一侧的启动：感知 → 封装 → 发件箱 → Hub，以及补做没有做的文字识别。
//!
//! 与 Hub 互不依赖：Hub 没有就绪、连不上时照常采集，采到的先留在发件箱里。

use std::sync::Arc;

use futures::FutureExt;
use tokio::task::JoinSet;
use uuid::Uuid;

use super::Parts;
use super::connection::stops_capture;
use super::sealing::SealingSink;
use super::upkeep::follow_outbox;
use crate::hub::location::HubLocation;
use crate::outbox::{
    EraseScope, HubIngestTransport, IngestOptions, IngestPipeline, OutboxError, OutboxLocation, PurgeDevice,
    PurgeFailed, TimeRange,
};
use crate::perception::coordinator::{Coordinator, CoordinatorOptions, CoordinatorSources};
use crate::perception::spool::{RawSpool, SpoolError, SpoolSettings};
use crate::perception::windows::WindowDecision;
use crate::seal::Sealer;
use crate::seal::deferred::{DeferredDependencies, DeferredRecognizer};

/// 没能启动。通常是数据目录写不了、磁盘满了。
#[derive(Debug, thiserror::Error)]
pub(super) enum StartError {
    #[error(transparent)]
    Spool(#[from] SpoolError),
    #[error(transparent)]
    Outbox(#[from] OutboxError),
}

impl StartError {
    /// 给用户看的类别。
    pub fn category(&self) -> &'static str {
        match self {
            Self::Spool(_) => "raw-spool",
            Self::Outbox(_) => "outbox",
        }
    }
}

impl Parts {
    /// 启动采集与发件箱，恢复用户上次的选择。一直在运行的部分放进 `tasks`。
    pub(super) async fn start_capture(&self, tasks: &mut JoinSet<()>) -> Result<(), StartError> {
        let spool = Arc::new(self.open_spool().await?);
        let ingest = Arc::new(self.open_ingest().await?);
        // 每次启动换一个：单调钟只在一次运行之内可以比较。
        let boot_id = Uuid::new_v4().to_string();
        let sealer = Sealer::new(self.privacy.clone(), self.platform.images.clone(), &boot_id);
        let sink = SealingSink { sealer: sealer.clone(), ingest: ingest.clone(), settings: self.mirror.clone() };
        let coordinator = Coordinator::new(CoordinatorOptions {
            sources: CoordinatorSources::new(&self.platform, self.target.clone(), self.clock.clone()),
            spool: spool.clone(),
            sink: Arc::new(sink),
            live: self.live.clone(),
            screen: self.configuration.screen.clone(),
            rules: self.exclusions.clone(),
            always_recognizes: false,
            warms_up_recognizer: true,
        });
        let coordinator = Arc::new(coordinator.await);

        let recognizer = self.deferred_recognizer(&coordinator, &ingest, spool, sealer);
        tasks.spawn(recognizer.run());
        let (board, state) = (self.board.clone(), coordinator.state());
        tasks.spawn(async move {
            let follow = board.follow(state, |inputs, state| {
                inputs.recording = state.recording;
                inputs.capture_error = state.last_error;
            });
            follow.await;
        });
        tasks.spawn(follow_outbox(self.board.clone(), ingest.clone()));
        let (mut hub, capture) = (self.connection.state(), coordinator.clone());
        tasks.spawn(async move {
            // 不改用户的选择：问题解决之后重新启动，照样恢复。
            if hub.wait_for(stops_capture).await.is_ok() {
                capture.stop().await;
            }
        });

        // 先有协调器再上传：Hub 可能立即下发墓碑，那时要能清掉这台设备上的画面。
        self.capture.set(coordinator);
        let mut connected = self.connection.connected();
        ingest.start_after(async move {
            // 连接的状态不再更新（正在停止）时也不等：上传随后就会停下。
            let _ = connected.wait_for(|connected| *connected).await;
        });
        self.ingest.set(ingest);
        self.recording.restore().await;
        Ok(())
    }

    async fn open_spool(&self) -> Result<RawSpool, SpoolError> {
        let settings = SpoolSettings::new(self.configuration.spool, self.configuration.screen.encode_quality);
        let (root, codec) = (self.paths.raw(), self.platform.frames.clone());
        let (clock, zone) = (self.clock.clone(), self.device.time_zone.clone());
        // 要收拾上次异常退出留下的分段，逐个读过。
        let opening = tokio::task::spawn_blocking(move || RawSpool::open(root, settings, codec, clock, zone));
        opening.await.unwrap_or_else(|error| Err(std::io::Error::other(error).into()))
    }

    async fn open_ingest(&self) -> Result<IngestPipeline, OutboxError> {
        let location = match &self.location {
            HubLocation::Remote(remote) => OutboxLocation::remote(&self.paths, remote)?,
            _ => OutboxLocation::local(&self.paths),
        };
        let transport = HubIngestTransport::new(self.hub.clone(), EraseScope::AllDevices);
        let options = IngestOptions::new(self.platform.name);
        IngestPipeline::open(location, Arc::new(transport), self.purge_device(), options, self.clock.clone()).await
    }

    /// 清掉这台设备上发件箱之外的画面：原始缓冲，以及留给助手的。
    fn purge_device(&self) -> PurgeDevice {
        let capture = self.capture.clone();
        Arc::new(move |range: TimeRange| {
            let capture = capture.clone();
            let purge = async move {
                let capture = capture.get().map_err(|_| PurgeFailed)?;
                capture.erase(range.start(), range.end()).await.map(drop).map_err(|error| {
                    tracing::error!(%error, "raw frames could not be deleted");
                    PurgeFailed
                })
            };
            purge.boxed()
        })
    }

    fn deferred_recognizer(
        &self,
        coordinator: &Coordinator,
        ingest: &Arc<IngestPipeline>,
        spool: Arc<RawSpool>,
        sealer: Sealer,
    ) -> DeferredRecognizer {
        let (heavy_work, mirror, windows) =
            (coordinator.heavy_work(), self.mirror.clone(), self.exclusions.windows.clone());
        DeferredRecognizer::new(DeferredDependencies {
            queue: ingest.clone(),
            frames: spool,
            recognizer: self.platform.recognizer.clone(),
            sealer,
            clock: self.clock.clone(),
            is_allowed: Box::new(move || heavy_work.allows()),
            is_excluded: Arc::new(move |target| {
                let (app_id, app_name) = (target.app_id.as_deref(), target.app_name.as_deref());
                windows.decide_title(app_id, app_name, target.window_title.as_deref()) != WindowDecision::Allowed
            }),
            stores_images: Box::new(move || mirror.stores_images()),
            duty_cycle: self.configuration.recognition_duty_cycle,
        })
    }
}
