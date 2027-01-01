//! 这台设备此刻的状态，以及需要用户知道的问题（`amai.node.v1.NodeStatus`）。
//!
//! 只由各部分的状态算出来：菜单、设置页与引导显示的是同一份（[`StatusBoard`]）。只有状态与取值，没有句子
//!（界面与外壳各自按语言给出文字），也不含任何采集到的内容。

use std::sync::Mutex;

use amai_contract::hub as hubpb;
use amai_contract::node as pb;
use tokio::sync::watch;

use super::connection::stops_capture;
use crate::outbox::OutboxStatus;
use crate::platform::{Permission, PermissionStatus};
use crate::wire::timestamp;

/// 连续失败这么多次才提示：偶尔一次会自己恢复。
const GENERATION_FAILURE_THRESHOLD: i32 = 3;

/// 给界面的状态，以及外壳自己还要用的部分。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Status {
    pub node: pb::NodeStatus,
    /// Hub 上记忆生成的状态，菜单里的一行用它。还没连上时为 `None`。
    pub generation: Option<hubpb::MemoryGenerationStatus>,
}

/// 算出状态所需的全部输入。
#[derive(Clone, Debug, Default)]
pub struct StatusInputs {
    /// Node 没能启动时的错误类别。此时其余各项都没有意义。
    pub startup_error: Option<String>,
    /// 配置文件里不能用、用了缺省值的那几项。
    pub config_problems: Vec<pb::ConfigProblem>,
    pub recording: pb::Recording,
    /// 最近一次截图失败的类别。
    pub capture_error: Option<String>,
    pub permissions: Vec<PermissionReading>,
    pub hub: pb::HubConnection,
    /// Hub 上记忆生成的状态。还没连上时为 `None`。
    pub generation: Option<hubpb::MemoryGenerationStatus>,
    pub outbox: pb::Outbox,
    pub update: pb::Update,
    pub onboarding_required: bool,
    /// 没有注册成功的聊天快捷键（显示的写法）。
    pub hot_key_unavailable: Option<String>,
    pub platform: pb::Platform,
    pub app_version: String,
    pub device_id: String,
    pub device_control: pb::DeviceControl,
}

impl StatusInputs {
    /// 没能启动，`category` 是错误的类别。不会再有采集了，不能一直显示正在启动。
    pub fn startup_failed(&mut self, category: &str) {
        self.startup_error = Some(category.to_owned());
        self.recording.state = pb::RecordingState::Paused.into();
    }
}

/// 一项系统权限现在的情况。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PermissionReading {
    pub permission: Permission,
    pub status: PermissionStatus,
    /// 启动时还没有、运行中才授予的，且这个系统要重新启动应用才生效。
    pub needs_relaunch: bool,
}

/// 各部分的状态汇在这里，每变一次重算一遍，真的变了才通知。
pub struct StatusBoard {
    inputs: Mutex<StatusInputs>,
    status: watch::Sender<Status>,
}

impl StatusBoard {
    pub fn new(inputs: StatusInputs) -> Self {
        Self { status: watch::Sender::new(status(&inputs)), inputs: Mutex::new(inputs) }
    }

    pub fn subscribe(&self) -> watch::Receiver<Status> {
        self.status.subscribe()
    }

    pub fn update(&self, change: impl FnOnce(&mut StatusInputs)) {
        // 拿着锁发布：两处同时改时，后发布的那份一定包含了两处的改动。
        let mut inputs = self.inputs.lock().unwrap();
        change(&mut inputs);
        let status = status(&inputs);
        self.status.send_if_modified(|current| {
            let changed = *current != status;
            *current = status;
            changed
        });
    }

    /// 跟着一个来源，直到它不再变化。
    pub async fn follow<T: Clone>(&self, mut source: watch::Receiver<T>, apply: impl Fn(&mut StatusInputs, T)) {
        loop {
            let value = source.borrow_and_update().clone();
            self.update(|inputs| apply(inputs, value));
            if source.changed().await.is_err() {
                return;
            }
        }
    }
}

fn status(inputs: &StatusInputs) -> Status {
    Status { node: node_status(inputs), generation: inputs.generation.clone() }
}

pub fn outbox_message(outbox: &OutboxStatus) -> pb::Outbox {
    let count = |count: u64| i64::try_from(count).unwrap_or(i64::MAX);
    pb::Outbox {
        pending: count(outbox.pending()),
        pending_bytes: count(outbox.bytes),
        oldest_pending_time: outbox.oldest.map(timestamp).into(),
        last_accepted_time: outbox.last_accepted.map(timestamp).into(),
        dropped: count(outbox.overflowed),
        ..Default::default()
    }
}

pub fn node_status(inputs: &StatusInputs) -> pb::NodeStatus {
    pb::NodeStatus {
        recording: Some(inputs.recording.clone()).into(),
        hub: Some(inputs.hub.clone()).into(),
        issues: issues(inputs),
        permissions: inputs.permissions.iter().map(permission_message).collect(),
        outbox: Some(inputs.outbox.clone()).into(),
        update: Some(inputs.update.clone()).into(),
        onboarding_required: inputs.onboarding_required,
        platform: inputs.platform.into(),
        app_version: inputs.app_version.clone(),
        device_id: inputs.device_id.clone(),
        device_control: Some(inputs.device_control.clone()).into(),
        ..Default::default()
    }
}

pub fn permission_message(reading: &PermissionReading) -> pb::Permission {
    pb::Permission {
        kind: match reading.permission {
            Permission::ScreenRecording => pb::PermissionKind::ScreenRecording,
            Permission::Accessibility => pb::PermissionKind::Accessibility,
        }
        .into(),
        state: match reading.status {
            PermissionStatus::Granted => pb::PermissionState::Granted,
            PermissionStatus::Denied => pb::PermissionState::NotGranted,
            PermissionStatus::NotRequired => pb::PermissionState::NotRequired,
        }
        .into(),
        needs_relaunch: reading.needs_relaunch,
        ..Default::default()
    }
}

/// 只在异常时有内容，按重要性排列；正常运行时为空。
pub fn issues(inputs: &StatusInputs) -> Vec<pb::Issue> {
    use pb::{HubPhase, IssueAction as Action, IssueKind as Kind, RecordingState};

    // 这两种情况下别的提示都是它们的后果，只说这一条。
    if let Some(category) = &inputs.startup_error {
        return vec![issue(Kind::Startup, &[Action::Relaunch], category)];
    }
    if stops_capture(&inputs.hub) {
        return vec![issue(Kind::HubProcess, &[Action::OpenDownloads], "")];
    }
    let phase = inputs.hub.phase.as_known().unwrap_or_default();

    let mut list = Vec::new();
    if !inputs.config_problems.is_empty() {
        let config_problems = inputs.config_problems.clone();
        list.push(pb::Issue { config_problems, ..issue(Kind::Config, &[Action::RevealConfig], "") });
    }

    match inputs.recording.state.as_known().unwrap_or_default() {
        RecordingState::PermissionMissing => {
            list.push(issue(Kind::ScreenRecordingPermission, &[Action::GrantScreenRecording, Action::Relaunch], ""))
        }
        RecordingState::Failing => {
            let detail = inputs.capture_error.as_deref().unwrap_or_default();
            list.push(issue(Kind::CaptureFailing, &[Action::OpenStatus], detail));
        }
        _ => {}
    }

    // 没有开启记忆生成不是异常（活动页会说明）。引导期间还没有选模型，也不提示。
    if let Some(generation) = inputs.generation.as_ref().filter(|g| g.enabled && !inputs.onboarding_required) {
        list.extend(generation_issue(generation));
    }

    if inputs.hub.remote {
        if is_connection_problem(phase) || inputs.hub.needs_update {
            list.push(issue(Kind::HubConnection, &[Action::OpenDevices], ""));
        }
    } else {
        match phase {
            // 升级数据库中途重新启动只会从头再来：不给这个按钮。
            HubPhase::UpgradingDatabase => list.push(issue(Kind::HubProcess, &[], "")),
            HubPhase::Adopting | HubPhase::Restarting | HubPhase::Failed | HubPhase::Incompatible => {
                list.push(issue(Kind::HubProcess, &[Action::Relaunch], ""));
            }
            _ => {}
        }
    }

    if let Some(hot_key) = inputs.hot_key_unavailable.as_ref().filter(|_| !inputs.onboarding_required) {
        list.push(issue(Kind::HotKey, &[Action::OpenAssistantSettings], hot_key));
    }
    list
}

fn generation_issue(generation: &hubpb::MemoryGenerationStatus) -> Option<pb::Issue> {
    use hubpb::MemoryEngineReadiness as Readiness;
    use pb::{IssueAction as Action, IssueKind as Kind};

    let model = |kind| Some(issue(kind, &[Action::OpenModelSettings], ""));
    match generation.engine_readiness.as_known().unwrap_or_default() {
        Readiness::NotConfigured => model(Kind::ModelNotConfigured),
        Readiness::CloudNotConfirmed => model(Kind::ModelNotConfirmed),
        Readiness::Unavailable => model(Kind::ModelUnavailable),
        // 没有给出状态：Hub 没有接入记忆生成，不是模型的问题。
        Readiness::Ready | Readiness::Unspecified => (generation.consecutive_failures >= GENERATION_FAILURE_THRESHOLD)
            .then(|| issue(Kind::GenerationFailing, &[Action::OpenStatus], "")),
    }
}

/// 到远程 Hub 的连接需要用户知道。正在连接不算。
fn is_connection_problem(phase: pb::HubPhase) -> bool {
    matches!(
        phase,
        pb::HubPhase::Unreachable
            | pb::HubPhase::NeedsPairing
            | pb::HubPhase::IdentityChanged
            | pb::HubPhase::Incompatible
    )
}

fn issue(kind: pb::IssueKind, actions: &[pb::IssueAction], detail: &str) -> pb::Issue {
    pb::Issue {
        kind: kind.into(),
        actions: actions.iter().map(|&action| action.into()).collect(),
        detail: detail.to_owned(),
        ..Default::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::problem;
    use hubpb::{MemoryEngineReadiness, MemoryGenerationStatus};
    use pb::{
        HubConnection, HubFailure, HubPhase, IssueAction as Action, IssueKind as Kind, Recording, RecordingState,
    };

    fn healthy() -> StatusInputs {
        StatusInputs {
            recording: recording(RecordingState::Running),
            hub: hub(HubPhase::Connected, false),
            generation: Some(generation(MemoryEngineReadiness::Ready, 0)),
            platform: pb::Platform::Macos,
            app_version: "0.5.0".into(),
            ..Default::default()
        }
    }

    fn recording(state: RecordingState) -> Recording {
        Recording { state: state.into(), ..Default::default() }
    }

    fn hub(phase: HubPhase, remote: bool) -> HubConnection {
        HubConnection { phase: phase.into(), remote, ..Default::default() }
    }

    fn generation(readiness: MemoryEngineReadiness, failures: i32) -> MemoryGenerationStatus {
        MemoryGenerationStatus {
            enabled: true,
            engine_readiness: readiness.into(),
            consecutive_failures: failures,
            ..Default::default()
        }
    }

    fn kinds(inputs: &StatusInputs) -> Vec<Kind> {
        issues(inputs).iter().map(|issue| issue.kind.as_known().unwrap()).collect()
    }

    fn actions(inputs: &StatusInputs) -> Vec<Action> {
        issues(inputs).iter().flat_map(|issue| issue.actions.iter().map(|action| action.as_known().unwrap())).collect()
    }

    #[tokio::test]
    async fn the_board_publishes_only_real_changes() {
        let board = StatusBoard::new(healthy());
        let mut status = board.subscribe();
        board.update(|inputs| inputs.recording = recording(RecordingState::Running));
        assert!(!status.has_changed().unwrap());

        // 界面的状态没有变，菜单要用的变了：照样通知。
        board.update(|inputs| inputs.generation.as_mut().unwrap().pending_regenerations = 3);
        assert!(status.has_changed().unwrap());
        assert_eq!(status.borrow_and_update().generation.as_ref().unwrap().pending_regenerations, 3);

        let source = watch::Sender::new(HubPhase::Connected);
        let following = board.follow(source.subscribe(), |inputs, phase| inputs.hub = hub(phase, false));
        let changing = async {
            source.send_replace(HubPhase::Restarting);
            status.changed().await.unwrap();
            assert_eq!(status.borrow_and_update().node.issues.len(), 1);
            drop(source);
        };
        tokio::join!(following, changing);
    }

    #[test]
    fn nothing_to_report_when_everything_works() {
        assert!(issues(&healthy()).is_empty());
        // 暂停、还在启动、还没有连上过，都不是问题。
        for state in [RecordingState::Paused, RecordingState::Unspecified] {
            assert!(issues(&StatusInputs { recording: recording(state), ..healthy() }).is_empty());
        }
        for phase in [HubPhase::Unspecified, HubPhase::Connecting] {
            for remote in [false, true] {
                assert!(issues(&StatusInputs { hub: hub(phase, remote), generation: None, ..healthy() }).is_empty());
            }
        }
    }

    #[test]
    fn a_startup_error_hides_everything_else() {
        let inputs = StatusInputs {
            startup_error: Some("data-directory".into()),
            config_problems: vec![problem("screen.interval")],
            recording: recording(RecordingState::PermissionMissing),
            ..healthy()
        };
        assert_eq!(kinds(&inputs), [Kind::Startup]);
        assert_eq!(issues(&inputs)[0].detail, "data-directory");
    }

    #[test]
    fn legacy_data_is_the_only_issue_and_points_to_the_downloads() {
        let mut inputs = StatusInputs { recording: recording(RecordingState::PermissionMissing), ..healthy() };
        inputs.hub = HubConnection { failure: HubFailure::LegacyData.into(), ..hub(HubPhase::Failed, false) };
        assert_eq!(kinds(&inputs), [Kind::HubProcess]);
        assert_eq!(actions(&inputs), [Action::OpenDownloads]);
    }

    #[test]
    fn issues_are_ordered_by_importance() {
        let inputs = StatusInputs {
            config_problems: vec![problem("screen.interval")],
            recording: recording(RecordingState::Failing),
            capture_error: Some("noDisplay".into()),
            hub: hub(HubPhase::Restarting, false),
            generation: Some(generation(MemoryEngineReadiness::Unavailable, 9)),
            hot_key_unavailable: Some("⌘⇧Space".into()),
            ..healthy()
        };
        assert_eq!(
            kinds(&inputs),
            [Kind::Config, Kind::CaptureFailing, Kind::ModelUnavailable, Kind::HubProcess, Kind::HotKey]
        );
        assert_eq!(issues(&inputs)[0].config_problems, inputs.config_problems);
        assert_eq!(issues(&inputs)[1].detail, "noDisplay");
    }

    #[test]
    fn a_missing_permission_offers_the_settings_and_a_relaunch() {
        let inputs = StatusInputs { recording: recording(RecordingState::PermissionMissing), ..healthy() };
        assert_eq!(kinds(&inputs), [Kind::ScreenRecordingPermission]);
        assert_eq!(actions(&inputs), [Action::GrantScreenRecording, Action::Relaunch]);
    }

    #[test]
    fn upgrading_the_database_does_not_offer_a_relaunch() {
        let upgrading = StatusInputs { hub: hub(HubPhase::UpgradingDatabase, false), ..healthy() };
        assert_eq!(kinds(&upgrading), [Kind::HubProcess]);
        assert!(actions(&upgrading).is_empty());
        for phase in [HubPhase::Adopting, HubPhase::Restarting, HubPhase::Failed, HubPhase::Incompatible] {
            assert_eq!(actions(&StatusInputs { hub: hub(phase, false), ..healthy() }), [Action::Relaunch], "{phase:?}");
        }
    }

    #[test]
    fn a_remote_hub_points_to_the_devices_page() {
        for phase in [HubPhase::Unreachable, HubPhase::NeedsPairing, HubPhase::IdentityChanged, HubPhase::Incompatible]
        {
            let inputs = StatusInputs { hub: hub(phase, true), ..healthy() };
            assert_eq!(kinds(&inputs), [Kind::HubConnection], "{phase:?}");
            assert_eq!(actions(&inputs), [Action::OpenDevices]);
        }
        // 连着，但那边太旧，收不下这台设备的记录。
        let mut inputs = StatusInputs { hub: hub(HubPhase::Connected, true), ..healthy() };
        assert_eq!(kinds(&inputs), []);
        inputs.hub.needs_update = true;
        assert_eq!((kinds(&inputs), actions(&inputs)), (vec![Kind::HubConnection], vec![Action::OpenDevices]));
    }

    #[test]
    fn generation_problems_are_reported_only_while_it_is_enabled() {
        let cases = [
            (MemoryEngineReadiness::NotConfigured, 0, Some(Kind::ModelNotConfigured)),
            (MemoryEngineReadiness::CloudNotConfirmed, 0, Some(Kind::ModelNotConfirmed)),
            (MemoryEngineReadiness::Unavailable, 0, Some(Kind::ModelUnavailable)),
            (MemoryEngineReadiness::Ready, 2, None),
            (MemoryEngineReadiness::Ready, 3, Some(Kind::GenerationFailing)),
            (MemoryEngineReadiness::Unspecified, 0, None),
        ];
        for (readiness, failures, expected) in cases {
            let mut inputs = StatusInputs { generation: Some(generation(readiness, failures)), ..healthy() };
            assert_eq!(kinds(&inputs), Vec::from_iter(expected), "{readiness:?} {failures}");
            // 引导期间不提示。
            inputs.onboarding_required = true;
            assert!(issues(&inputs).is_empty());
            inputs.onboarding_required = false;
            inputs.generation.as_mut().unwrap().enabled = false;
            assert!(issues(&inputs).is_empty());
        }
    }

    #[test]
    fn permissions_keep_their_state() {
        let reading = PermissionReading {
            permission: Permission::ScreenRecording,
            status: PermissionStatus::Granted,
            needs_relaunch: true,
        };
        let status = node_status(&StatusInputs { permissions: vec![reading], ..healthy() });
        let permission = &status.permissions[0];
        assert_eq!(permission.kind, pb::PermissionKind::ScreenRecording);
        assert_eq!(permission.state, pb::PermissionState::Granted);
        assert!(permission.needs_relaunch);
        assert_eq!(status.platform, pb::Platform::Macos);
    }
}
