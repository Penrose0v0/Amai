//! 记录的开关、系统权限与引导。
//!
//! 记录始终由用户打开。用户的选择（开着还是暂停）记在偏好里，退出不改变它，下次启动时照着恢复；
//! 引导完成之前、排除名单没有读全时不自动恢复。

use std::sync::Arc;

use amai_contract::node as pb;
use connectrpc::ConnectError;
use tokio::sync::watch;

use super::Started;
use super::shell::Shell;
use super::status::PermissionReading;
use crate::outbox::IngestPipeline;
use crate::perception::coordinator::Coordinator;
use crate::platform::{Permission, PermissionSource, PermissionStatus};
use crate::preferences::{self, CaptureIntent, PreferenceStore};

const PERMISSIONS: [Permission; 2] = [Permission::ScreenRecording, Permission::Accessibility];

pub struct RecordingOptions {
    pub preferences: Arc<dyn PreferenceStore>,
    pub permissions: Arc<dyn PermissionSource>,
    pub shell: Arc<dyn Shell>,
    pub capture: Started<Coordinator>,
    pub ingest: Started<IngestPipeline>,
    /// 排除规则与用户写的一致（[`crate::config::Loaded::exclusions_intact`]）。
    pub exclusions_intact: bool,
}

pub struct Recording {
    options: RecordingOptions,
    /// 启动时有没有屏幕录制的权限：运行中才授予的，要重新启动才生效。
    could_record_at_launch: bool,
    needs_onboarding: watch::Sender<bool>,
}

impl Recording {
    pub fn new(options: RecordingOptions) -> Self {
        let could_record_at_launch = options.permissions.status(Permission::ScreenRecording).allows();
        let needs_onboarding = watch::Sender::new(preferences::needs_onboarding(&*options.preferences));
        Self { options, could_record_at_launch, needs_onboarding }
    }

    // MARK: 开关

    /// 用户开始或暂停记录。暂停总会照做，返回错误时是没有记住这个选择，下次启动会恢复记录。
    pub async fn set(&self, recording: bool) -> Result<pb::Recording, ConnectError> {
        let capture = self.options.capture.get()?;
        if recording {
            // 先记下来：没能照做时，下次启动仍然知道用户要的是什么。
            self.remember(CaptureIntent::Running)?;
            capture.start().await;
        } else {
            // 停下要等正在进行的那一次采集，界面在那之前就显示已暂停：等完再记，用户这时关掉窗口或退出，选择就丢了。
            // 没有记住也照样停下。
            let remembered = self.remember(CaptureIntent::Paused);
            capture.pause().await;
            remembered?;
        }
        Ok(capture.state().borrow().recording.clone())
    }

    /// 启动时恢复用户上次的选择。还没有选过时什么都不做。
    pub async fn restore(&self) {
        let RecordingOptions { preferences, capture, exclusions_intact, .. } = &self.options;
        let Ok(capture) = capture.get() else { return };
        match preferences::capture_intent(&**preferences) {
            _ if *self.needs_onboarding.borrow() => {}
            Some(CaptureIntent::Running) if *exclusions_intact => capture.start().await,
            // 用户不许采集的内容可能就在读不出来的那部分里，要用户看过之后自己开始。
            Some(CaptureIntent::Running) => {
                tracing::warn!("recording is not resumed: the exclusion list could not be read completely");
            }
            // 重新启动之后也是用户关掉的，时间线上不是缺了一段数据。
            Some(CaptureIntent::Paused) => capture.pause().await,
            None => {}
        }
    }

    fn remember(&self, intent: CaptureIntent) -> Result<(), ConnectError> {
        preferences::set_capture_intent(&*self.options.preferences, intent).map_err(not_saved)
    }

    pub async fn metrics(&self) -> Result<pb::CaptureMetrics, ConnectError> {
        let RecordingOptions { capture, ingest, .. } = &self.options;
        let outbox = ingest.get()?.status().await.map_err(|error| ConnectError::internal(error.to_string()))?;
        Ok(pb::CaptureMetrics {
            pending_recognitions: outbox.awaiting_recognition.try_into().unwrap_or(i32::MAX),
            ..capture.get()?.metrics()
        })
    }

    // MARK: 权限

    /// 要问系统，可能阻塞。
    pub fn permissions(&self) -> Vec<PermissionReading> {
        PERMISSIONS.map(|permission| self.reading(permission)).into()
    }

    /// 系统还会弹出提示时弹出，否则打开系统设置。要问系统，可能阻塞。
    pub fn request_permission(&self, permission: Permission) -> PermissionReading {
        if !self.options.permissions.request(permission) {
            self.options.permissions.open_settings(permission);
        }
        self.reading(permission)
    }

    pub fn open_permission_settings(&self, permission: Permission) {
        self.options.permissions.open_settings(permission);
    }

    fn reading(&self, permission: Permission) -> PermissionReading {
        let status = self.options.permissions.status(permission);
        // 辅助功能的权限立即生效。
        let needs_relaunch = permission == Permission::ScreenRecording
            && status == PermissionStatus::Granted
            && !self.could_record_at_launch;
        PermissionReading { permission, status, needs_relaunch }
    }

    // MARK: 引导

    pub fn needs_onboarding(&self) -> watch::Receiver<bool> {
        self.needs_onboarding.subscribe()
    }

    /// 引导完成，开始记录。返回是不是正在重新启动：屏幕录制刚刚授予时，要重新启动之后才能开始。
    ///
    /// 从设置里重新打开引导的用户已经选过，保持原来的状态。
    pub async fn finish_onboarding(&self) -> Result<bool, ConnectError> {
        let RecordingOptions { preferences, permissions, shell, .. } = &self.options;
        preferences::complete_onboarding(&**preferences).map_err(not_saved)?;
        self.needs_onboarding.send_replace(false);
        let has_chosen = preferences::capture_intent(&**preferences).is_some();
        let relaunches = !self.could_record_at_launch && permissions.status(Permission::ScreenRecording).allows();
        if relaunches {
            if !has_chosen {
                self.remember(CaptureIntent::Running)?;
            }
            shell.relaunch();
            return Ok(true);
        }
        if !has_chosen {
            self.set(true).await?;
        }
        // 没有做成时留着，页面要说明原因。
        shell.close_onboarding();
        Ok(false)
    }

    /// 只是再看一遍：记录不停，[`Self::needs_onboarding`] 也不变，菜单仍然照实显示在不在记录。
    pub fn reopen_onboarding(&self) {
        self.options.shell.show_onboarding();
    }
}

fn not_saved(error: preferences::PreferenceError) -> ConnectError {
    tracing::error!(%error, "a choice about recording was not saved");
    ConnectError::internal(error.to_string())
}
