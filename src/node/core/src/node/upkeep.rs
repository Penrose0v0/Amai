//! Node 运行期间一直在后台做的事：汇总状态、跟着 Hub 的变更、跟着用户的焦点。

use std::pin::pin;
use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub::ChangeKind;
use futures::StreamExt;
use tokio::sync::{Notify, watch};
use tokio::task::JoinSet;
use tokio::time::{Instant, sleep, sleep_until};
use tokio_util::sync::CancellationToken;

use super::Parts;
use super::changes::{ChangeFeed, ChangeUpdate};
use super::recording::Recording;
use super::status::{StatusBoard, outbox_message};
use crate::hub::auth::DeviceKeyAuthenticator;
use crate::hub::settings_mirror::SettingsMirror;
use crate::outbox::IngestPipeline;
use crate::platform::SystemEvent;

/// 缺少权限时隔多久再看：用户多半正在系统设置里授权，回来就该看到结果。
const PERMISSION_WANTED: Duration = Duration::from_secs(2);
/// 权限齐全时隔多久确认一次。
const PERMISSION_GRANTED: Duration = Duration::from_secs(30);
const OUTBOX_INTERVAL: Duration = Duration::from_secs(10);
const DEVICE_ID_RETRY: Duration = Duration::from_secs(1);

/// 没有收到变更时隔多久重读一次：模型服务能不能用不在变更里。
const MIRROR_INTERVAL: Duration = Duration::from_secs(60);
/// 设置改了：要不要保存画面也在里面，尽快照做。
const SETTINGS_DELAY: Duration = Duration::from_millis(300);
/// 整理出了新的内容：进度多半也变了。整理期间变更接连不断，攒一会儿再读。
const PROGRESS_DELAY: Duration = Duration::from_secs(10);

pub(super) fn spawn(parts: &Parts, tasks: &mut JoinSet<()>) {
    let connected = parts.connection.connected();
    tasks.spawn(follow_parts(parts));
    tasks.spawn(follow_permissions(parts.board.clone(), parts.recording.clone()));
    tasks.spawn(refresh_settings(parts.changes.clone(), parts.mirror.clone(), connected.clone()));
    if let Some(identity) = &parts.identity
        && !parts.location.is_remote()
    {
        tasks.spawn(find_device_id(parts.board.clone(), identity.clone(), connected.clone()));
    }

    let (changes, source) = (parts.changes.clone(), Arc::new(parts.hub.clone()));
    // 任务整个被取消，不需要另外的信号。
    tasks.spawn(async move { changes.run(source, connected, CancellationToken::new()).await });
    let assistant = parts.assistant.clone();
    tasks.spawn(async move { assistant.run(CancellationToken::new()).await });
    let (assistant, mut target) = (parts.assistant.clone(), parts.target.watch());
    tasks.spawn(async move {
        while target.changed().await.is_ok() {
            assistant.frontmost_changed();
        }
    });
    spawn_agent(parts, tasks);
}

/// 与 Amai Agent 有关的：它怎样连着 Amai、等用户批准的操作，以及醒来之后马上重连。
fn spawn_agent(parts: &Parts, tasks: &mut JoinSet<()>) {
    tasks.spawn(parts.access.clone().run());
    tasks.spawn(parts.approvals.clone().watch_hub(parts.connection.connected()));
    tasks.spawn(parts.approvals.clone().show_panel());

    let awake = Arc::new(Notify::new());
    let subscription = parts.platform.system.subscribe({
        let awake = awake.clone();
        Arc::new(move |event| {
            if matches!(event, SystemEvent::DidWake | SystemEvent::NetworkChanged) {
                awake.notify_one();
            }
        })
    });
    let (chosen, approvals) = (parts.chosen.clone(), parts.approvals.clone());
    tasks.spawn(async move {
        let _subscription = subscription;
        loop {
            awake.notified().await;
            chosen.agent().retry_now();
            approvals.retry_now();
        }
    });
}

fn follow_parts(parts: &Parts) -> impl Future<Output = ()> + Send + use<> {
    let board = parts.board.clone();
    let (hub, generation) = (parts.connection.state(), parts.mirror.generation());
    let (onboarding, hot_key) = (parts.recording.needs_onboarding(), parts.settings.unavailable_hot_key());
    let control = parts.control.status();
    async move {
        tokio::join!(
            board.follow(hub, |inputs, hub| inputs.hub = hub),
            board.follow(generation, |inputs, generation| inputs.generation = generation),
            board.follow(control, |inputs, control| inputs.device_control = control),
            board.follow(onboarding, |inputs, is_required| inputs.onboarding_required = is_required),
            board.follow(hot_key, |inputs, hot_key| inputs.hot_key_unavailable = hot_key),
        );
    }
}

async fn follow_permissions(board: Arc<StatusBoard>, recording: Arc<Recording>) {
    loop {
        let recording = recording.clone();
        let Ok(readings) = tokio::task::spawn_blocking(move || recording.permissions()).await else { return };
        let is_wanted = readings.iter().any(|reading| !reading.status.allows());
        board.update(|inputs| inputs.permissions = readings);
        sleep(if is_wanted { PERMISSION_WANTED } else { PERMISSION_GRANTED }).await;
    }
}

pub(super) async fn follow_outbox(board: Arc<StatusBoard>, ingest: Arc<IngestPipeline>) {
    loop {
        match ingest.status().await {
            Ok(status) => board.update(|inputs| inputs.outbox = outbox_message(&status)),
            Err(error) => tracing::warn!(%error, "the outbox could not be read"),
        }
        sleep(OUTBOX_INTERVAL).await;
    }
}

/// 同机的设备在第一次登录时自动登记，之后才有标识。
async fn find_device_id(
    board: Arc<StatusBoard>,
    identity: Arc<DeviceKeyAuthenticator>,
    mut connected: watch::Receiver<bool>,
) {
    while connected.wait_for(|connected| *connected).await.is_ok() {
        match identity.device_id().await {
            Ok(Some(id)) => return board.update(|inputs| inputs.device_id = id),
            Ok(None) => {}
            Err(error) => tracing::warn!(%error, "the device identity could not be read"),
        }
        sleep(DEVICE_ID_RETRY).await;
    }
}

/// 让 [`SettingsMirror`] 跟上 Hub：设置改了、整理有了进展之后重读，此外每分钟读一次。
async fn refresh_settings(changes: ChangeFeed, mirror: Arc<SettingsMirror>, connected: watch::Receiver<bool>) {
    let mut updates = pin!(changes.subscribe(""));
    let mut refresh_at = Instant::now() + MIRROR_INTERVAL;
    loop {
        tokio::select! {
            update = updates.next() => {
                let Some(update) = update else { return };
                if let Some(delay) = refresh_delay(&update) {
                    // 已经排好的不往后推：变更接连不断时也读得到。
                    refresh_at = refresh_at.min(Instant::now() + delay);
                }
            }
            () = sleep_until(refresh_at) => {
                if *connected.borrow()
                    && let Err(error) = mirror.refresh().await
                {
                    tracing::debug!(%error, "the hub settings could not be read");
                }
                refresh_at = Instant::now() + MIRROR_INTERVAL;
            }
        }
    }
}

fn refresh_delay(update: &ChangeUpdate) -> Option<Duration> {
    if update.reset_required {
        return Some(SETTINGS_DELAY);
    }
    let delays = update.changes.iter().filter_map(|change| match change.kind.as_known()? {
        ChangeKind::Settings => Some(SETTINGS_DELAY),
        ChangeKind::Activity | ChangeKind::Memory => Some(PROGRESS_DELAY),
        _ => None,
    });
    delays.min()
}
