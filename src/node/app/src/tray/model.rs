//! 菜单栏（托盘）里显示什么：只由状态算出来，不碰系统。
//!
//! 菜单面向普通用户，只有状态、暂停与继续、几个入口；指标在设置的「运行状态」里。正常时只有一行状态，出了问题才列出问题与
//! 建议的操作。

use amai_contract::node as pb;
use jiff::Timestamp;

use crate::menu::Command;
use crate::node::ShellStatus;
use crate::strings::{Strings, fill};
use crate::update::UpdateState;

#[derive(Clone, Debug, PartialEq)]
pub enum Row {
    /// 只是说明，不能点。
    Text(String),
    Item {
        title: String,
        command: Command,
        enabled: bool,
    },
    Separator,
}

impl Row {
    fn item(title: impl Into<String>, command: Command) -> Self {
        Self::Item { title: title.into(), command, enabled: true }
    }
}

/// 图标说明现在记不记录、有没有要用户处理的问题。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Icon {
    Recording,
    #[default]
    Paused,
    Warning,
}

pub fn icon(status: &pb::NodeStatus) -> Icon {
    use pb::RecordingState as State;
    // 引导期间还没有开始记录，不是异常。
    if status.onboarding_required && !startup_failed(status) {
        return Icon::Paused;
    }
    if !status.issues.is_empty() {
        return Icon::Warning;
    }
    match recording_state(status) {
        State::Running => Icon::Recording,
        State::Paused | State::Unspecified => Icon::Paused,
        State::PermissionMissing | State::Failing => Icon::Warning,
    }
}

/// 算出菜单所需的全部输入。
#[derive(Clone, Copy, Debug)]
pub struct Input<'a> {
    pub status: &'a ShellStatus,
    pub update: &'a UpdateState,
    /// 打开助手的快捷键，显示的写法。
    pub hot_key: Option<&'a str>,
    pub now: Timestamp,
}

pub fn rows(input: &Input, strings: &Strings) -> Vec<Row> {
    let status = &input.status.node;
    if status.onboarding_required && !startup_failed(status) {
        return vec![
            Row::Text(strings.not_started.clone()),
            Row::Separator,
            Row::item(&strings.continue_setup, Command::ContinueSetup),
            Row::Separator,
            Row::item(&strings.quit, Command::Quit),
        ];
    }

    let mut rows = update_rows(input.update, strings);
    rows.push(Row::Text(status_title(status, strings).to_owned()));
    if let Some(generation) = &input.status.generation {
        if !generation.enabled {
            rows.push(Row::Text(strings.generation_off.clone()));
        } else if let Some(until) = generation.processed_until.as_option()
            && let Ok(until) = Timestamp::new(until.seconds, until.nanos)
        {
            rows.push(Row::Text(fill(&strings.generated_until, &[&strings.ago(until, input.now)])));
        }
    }

    if !status.issues.is_empty() {
        rows.push(Row::Separator);
        for issue in &status.issues {
            rows.push(Row::Text(format!("⚠︎ {}", issue_message(issue, status, strings))));
            rows.extend(issue.actions.iter().filter_map(|action| action_row(action.as_known()?, strings)));
        }
    }

    rows.push(Row::Separator);
    rows.push(recording_row(status, strings));
    rows.push(Row::Separator);
    rows.push(Row::item(&strings.open, Command::OpenMain));
    if let Some(hot_key) = input.hot_key {
        rows.push(Row::item(fill(&strings.ask, &[hot_key]), Command::Ask));
    }
    rows.push(Row::Separator);
    rows.push(Row::item(&strings.settings, Command::OpenSettings(pb::SettingsPage::Unspecified)));
    rows.push(Row::Separator);
    rows.push(Row::item(&strings.quit, Command::Quit));
    rows
}

/// 新版本与上一次升级失败的提示，放在最上方。失败之后「更新到」就是重试。
fn update_rows(update: &UpdateState, strings: &Strings) -> Vec<Row> {
    let mut rows = Vec::new();
    if let Some(failure) = &update.failure {
        let message = if failure.detail.is_empty() {
            fill(&strings.update_failed, &[&failure.version])
        } else {
            fill(&strings.update_failed_detail, &[&failure.version, &failure.detail])
        };
        rows.push(Row::Text(format!("⚠︎ {message}")));
        rows.push(Row::item(&strings.open_downloads, Command::OpenDownloads));
        rows.push(Row::item(&strings.dismiss, Command::DismissUpdateFailure));
    }
    if let Some(version) = &update.available {
        rows.push(if update.is_installing {
            Row::Text(fill(&strings.updating_to, &[version]))
        } else {
            Row::item(fill(&strings.update_to, &[version]), Command::InstallUpdate)
        });
    }
    if !rows.is_empty() {
        rows.push(Row::Separator);
    }
    rows
}

fn startup_failed(status: &pb::NodeStatus) -> bool {
    status.issues.iter().any(|issue| issue.kind == pb::IssueKind::Startup)
}

fn recording_state(status: &pb::NodeStatus) -> pb::RecordingState {
    status.recording.state.as_known().unwrap_or_default()
}

pub(super) fn status_title<'a>(status: &pb::NodeStatus, strings: &'a Strings) -> &'a str {
    use pb::RecordingState as State;
    if startup_failed(status) {
        return &strings.startup_failed;
    }
    match recording_state(status) {
        State::Running | State::Failing => &strings.recording,
        State::Paused => &strings.paused,
        State::PermissionMissing => &strings.permission_missing,
        State::Unspecified => &strings.starting,
    }
}

/// 图标的说明，悬停的提示与读屏软件用它：状态说的是"Amai"，换成这一份的名字，和正式安装同时运行时分得出是哪一个。
pub(super) fn description(name: &str, status_title: &str) -> String {
    status_title.replacen("Amai", name, 1)
}

fn recording_row(status: &pb::NodeStatus, strings: &Strings) -> Row {
    use pb::RecordingState as State;
    let state = recording_state(status);
    let resume = state == State::Paused;
    Row::Item {
        title: if resume { &strings.resume } else { &strings.pause }.clone(),
        command: Command::SetRecording(resume),
        // 旧数据还没有迁移时没有地方可存，开始不了。
        enabled: state != State::Unspecified && !startup_failed(status) && !(resume && needs_migration(status)),
    }
}

fn needs_migration(status: &pb::NodeStatus) -> bool {
    status.hub.phase == pb::HubPhase::Failed && status.hub.failure == pb::HubFailure::LegacyData
}

fn action_row(action: pb::IssueAction, strings: &Strings) -> Option<Row> {
    use pb::{IssueAction as Action, SettingsPage as Page};
    let (title, command) = match action {
        Action::Unspecified => return None,
        Action::GrantScreenRecording => (&strings.action_grant_screen_recording, Command::GrantScreenRecording),
        Action::Relaunch => (&strings.action_relaunch, Command::Relaunch),
        Action::OpenStatus => (&strings.action_open_status, Command::OpenSettings(Page::Status)),
        Action::OpenModelSettings => (&strings.action_open_model_settings, Command::OpenSettings(Page::Model)),
        Action::OpenDevices => (&strings.action_open_devices, Command::OpenSettings(Page::Devices)),
        Action::RevealConfig => (&strings.action_reveal_config, Command::RevealConfig),
        Action::OpenDownloads => (&strings.action_open_downloads, Command::OpenDownloads),
        Action::OpenAssistantSettings => {
            (&strings.action_open_assistant_settings, Command::OpenSettings(Page::Assistant))
        }
    };
    Some(Row::item(title, command))
}

fn issue_message(issue: &pb::Issue, status: &pb::NodeStatus, strings: &Strings) -> String {
    use pb::IssueKind as Kind;
    let detail = issue.detail.as_str();
    match issue.kind.as_known().unwrap_or_default() {
        Kind::Unspecified => strings.issue_unknown.clone(),
        Kind::Startup => fill(&strings.issue_startup, &[detail]),
        Kind::Config => {
            let items: Vec<_> = issue.config_problems.iter().map(|problem| problem.item.as_str()).collect();
            fill(&strings.issue_config, &[&items.join(", ")])
        }
        Kind::ScreenRecordingPermission => strings.issue_screen_recording.clone(),
        Kind::CaptureFailing => {
            let detail = if detail.is_empty() { String::new() } else { fill(&strings.issue_detail, &[detail]) };
            fill(&strings.issue_capture_failing, &[&detail])
        }
        Kind::ModelNotConfigured => strings.issue_model_not_configured.clone(),
        Kind::ModelNotConfirmed => strings.issue_model_not_confirmed.clone(),
        Kind::ModelUnavailable => strings.issue_model_unavailable.clone(),
        Kind::GenerationFailing => strings.issue_generation_failing.clone(),
        Kind::HubProcess => hub_process_message(&status.hub, strings),
        Kind::HubConnection => hub_connection_message(&status.hub, strings),
        Kind::HotKey => fill(&strings.issue_hot_key, &[detail]),
    }
}

/// 本机的 Hub 出了什么事。
fn hub_process_message(hub: &pb::HubConnection, strings: &Strings) -> String {
    use pb::{HubFailure as Failure, HubPhase as Phase};
    let unreachable = |reason: &str| fill(&strings.hub_unreachable_reason, &[reason]);
    match hub.phase.as_known().unwrap_or_default() {
        Phase::Adopting => strings.hub_adopting.clone(),
        Phase::UpgradingDatabase => fill(&strings.hub_upgrading, &[&hub.progress_percent.to_string()]),
        Phase::Restarting => unreachable(&fill(&strings.hub_restarting, &[&hub.attempt.to_string()])),
        Phase::Incompatible => unreachable(&fill(&strings.hub_incompatible, &[&hub.hub_version])),
        Phase::Failed => match hub.failure.as_known().unwrap_or_default() {
            Failure::Unspecified => strings.hub_unreachable.clone(),
            Failure::MissingExecutable => unreachable(&strings.hub_missing_executable),
            Failure::Adoption => unreachable(&strings.hub_adoption_failed),
            Failure::DatabaseInUse => unreachable(&strings.hub_database_in_use),
            Failure::LegacyData => strings.hub_legacy_data.clone(),
            Failure::DatabaseUpgrade => unreachable(&strings.hub_upgrade_failed),
            Failure::DiskSpace => unreachable(&strings.hub_disk_space),
            Failure::Rejected => unreachable(&strings.hub_rejected),
        },
        _ => strings.hub_unreachable.clone(),
    }
}

/// 到另一台设备上的 Hub 的连接出了什么事。
fn hub_connection_message(hub: &pb::HubConnection, strings: &Strings) -> String {
    use pb::HubPhase as Phase;
    match hub.phase.as_known().unwrap_or_default() {
        Phase::NeedsPairing => fill(&strings.remote_needs_pairing, &[&hub.name]),
        Phase::IdentityChanged => strings.remote_identity_changed.clone(),
        Phase::Incompatible => fill(&strings.hub_incompatible, &[&hub.hub_version]),
        // 连着还要说明的只有一种情况：那边太旧（needs_update）。
        Phase::Connected => fill(&strings.remote_needs_update, &[&hub.name]),
        _ => fill(&strings.remote_unreachable, &[&hub.name]),
    }
}

#[cfg(test)]
mod tests {
    use amai_contract::hub;
    use pb::{HubConnection, HubFailure, HubPhase, IssueAction, IssueKind, RecordingState, SettingsPage};

    use super::*;
    use crate::update::UpdateFailure;
    use amai_node_core::config::Language;

    const NOW: &str = "2026-12-27T12:00:00Z";

    fn status(state: RecordingState) -> ShellStatus {
        let mut status = ShellStatus::default();
        status.node.recording = Some(pb::Recording { state: state.into(), ..Default::default() }).into();
        status
    }

    fn with_issue(mut status: ShellStatus, kind: IssueKind, actions: &[IssueAction], detail: &str) -> ShellStatus {
        status.node.issues.push(pb::Issue {
            kind: kind.into(),
            actions: actions.iter().map(|&action| action.into()).collect(),
            detail: detail.into(),
            ..Default::default()
        });
        status
    }

    fn menu(status: &ShellStatus, update: &UpdateState) -> Vec<Row> {
        let input = Input { status, update, hot_key: Some("⇧⌘Space"), now: NOW.parse().unwrap() };
        rows(&input, Strings::of(Language::En))
    }

    fn texts(rows: &[Row]) -> Vec<&str> {
        rows.iter()
            .map(|row| match row {
                Row::Text(text) | Row::Item { title: text, .. } => text.as_str(),
                Row::Separator => "-",
            })
            .collect()
    }

    fn command_titled(rows: &[Row], wanted: &str) -> Option<(Command, bool)> {
        rows.iter().find_map(|row| match row {
            Row::Item { title, command, enabled } if title == wanted => Some((*command, *enabled)),
            _ => None,
        })
    }

    #[test]
    fn the_description_names_the_installation() {
        let mut failed = status(RecordingState::Unspecified);
        failed.node.issues.push(pb::Issue { kind: IssueKind::Startup.into(), ..Default::default() });
        let mut all: Vec<ShellStatus> = vec![failed];
        all.extend(
            [
                RecordingState::Unspecified,
                RecordingState::Running,
                RecordingState::Failing,
                RecordingState::Paused,
                RecordingState::PermissionMissing,
            ]
            .map(status),
        );
        for language in [Language::En, Language::Ja, Language::ZhHans] {
            for status in &all {
                let title = status_title(&status.node, Strings::of(language));
                assert_eq!(description("Amai", title), title);
                assert!(description("Amai Dev", title).contains("Amai Dev"), "{language:?}: {title}");
            }
        }
        assert_eq!(
            description("Amai Dev", status_title(&all[4].node, Strings::of(Language::En))),
            "Amai Dev is paused"
        );
    }

    #[test]
    fn a_healthy_menu_is_short() {
        let mut status = status(RecordingState::Running);
        status.generation = Some(hub::MemoryGenerationStatus {
            enabled: true,
            processed_until: Some(buffa_types::google::protobuf::Timestamp {
                seconds: NOW.parse::<Timestamp>().unwrap().as_second() - 180,
                ..Default::default()
            })
            .into(),
            ..Default::default()
        });
        let rows = menu(&status, &UpdateState::default());
        assert_eq!(
            texts(&rows),
            [
                "Amai is recording",
                "Memory processed up to 3 minutes ago",
                "-",
                "Pause Recording",
                "-",
                "Open Amai",
                "Ask Amai (⇧⌘Space)",
                "-",
                "Settings…",
                "-",
                "Quit Amai",
            ]
        );
        assert_eq!(icon(&status.node), Icon::Recording);

        status.generation = Some(hub::MemoryGenerationStatus::default());
        assert!(texts(&menu(&status, &UpdateState::default())).contains(&"Memory generation is off"));
    }

    #[test]
    fn recording_can_be_paused_and_resumed() {
        let control = |state| {
            let rows = menu(&status(state), &UpdateState::default());
            let is_control = |row: &&Row| matches!(row, Row::Item { command: Command::SetRecording(_), .. });
            let Some(Row::Item { title, command, enabled }) = rows.iter().find(is_control).cloned() else { panic!() };
            (title, command, enabled)
        };
        assert_eq!(control(RecordingState::Running), ("Pause Recording".into(), Command::SetRecording(false), true));
        assert_eq!(control(RecordingState::Failing), ("Pause Recording".into(), Command::SetRecording(false), true));
        assert_eq!(
            control(RecordingState::PermissionMissing),
            ("Pause Recording".into(), Command::SetRecording(false), true)
        );
        assert_eq!(control(RecordingState::Paused), ("Resume Recording".into(), Command::SetRecording(true), true));
        // 还在启动：不下结论，也不能操作。
        assert!(!control(RecordingState::Unspecified).2);
    }

    #[test]
    fn onboarding_leaves_only_continue_and_quit() {
        let mut status = status(RecordingState::Paused);
        status.node.onboarding_required = true;
        let update = UpdateState { available: Some("9.0.0".into()), ..Default::default() };
        assert_eq!(
            texts(&menu(&status, &update)),
            ["Amai hasn't started recording", "-", "Continue Setup…", "-", "Quit Amai"]
        );
        assert_eq!(icon(&status.node), Icon::Paused);

        // 启动失败时继续不了设置：说明原因。
        let failed = with_issue(status, IssueKind::Startup, &[IssueAction::Relaunch], "data-directory");
        let rows = menu(&failed, &UpdateState::default());
        assert!(texts(&rows).starts_with(&[
            "Amai couldn't start",
            "-",
            "⚠︎ Initialization failed: data-directory",
            "Restart Amai"
        ]));
        assert!(!command_titled(&rows, "Resume Recording").unwrap().1);
        assert_eq!(icon(&failed.node), Icon::Warning);
    }

    #[test]
    fn problems_come_with_what_to_do_about_them() {
        let status = with_issue(
            status(RecordingState::PermissionMissing),
            IssueKind::ScreenRecordingPermission,
            &[IssueAction::GrantScreenRecording, IssueAction::Relaunch],
            "",
        );
        let status = with_issue(status, IssueKind::ModelUnavailable, &[IssueAction::OpenModelSettings], "");
        let status = with_issue(status, IssueKind::HotKey, &[IssueAction::OpenAssistantSettings], "⌃⌥A");
        let rows = menu(&status, &UpdateState::default());
        assert_eq!(texts(&rows)[0], "Amai is waiting for screen recording permission");
        assert!(
            texts(&rows)
                .contains(&"⚠︎ Could not register ⌃⌥A: another app may be using it. Choose a different combination.")
        );
        let expected = [
            ("Open Screen Recording Settings…", Command::GrantScreenRecording),
            ("Restart Amai", Command::Relaunch),
            ("Open Model Settings…", Command::OpenSettings(SettingsPage::Model)),
            ("Open Settings…", Command::OpenSettings(SettingsPage::Assistant)),
        ];
        for (title, command) in expected {
            assert_eq!(command_titled(&rows, title), Some((command, true)), "{title}");
        }
        assert_eq!(icon(&status.node), Icon::Warning);
    }

    #[test]
    fn unusable_settings_are_named() {
        let mut status =
            with_issue(status(RecordingState::Running), IssueKind::Config, &[IssueAction::RevealConfig], "");
        let problem = |item: &str| pb::ConfigProblem { item: item.into(), ..Default::default() };
        status.node.issues[0].config_problems = vec![problem("screen.interval"), problem("spool.maxAge")];
        let rows = menu(&status, &UpdateState::default());
        let message =
            "⚠︎ The configuration file has a value that can't be used; using the default: screen.interval, spool.maxAge";
        assert!(texts(&rows).contains(&message));
        assert_eq!(command_titled(&rows, "Show Configuration File"), Some((Command::RevealConfig, true)));
    }

    #[test]
    fn capture_failures_show_their_category_when_known() {
        let message = |detail| {
            let status = with_issue(status(RecordingState::Failing), IssueKind::CaptureFailing, &[], detail);
            issue_message(&status.node.issues[0], &status.node, Strings::of(Language::En))
        };
        assert_eq!(message("noDisplay"), "Screenshots keep failing (noDisplay); will retry automatically");
        assert_eq!(message(""), "Screenshots keep failing; will retry automatically");
    }

    /// 每一种 Hub 的状态都有说得通的一句话，不出现没有填上的占位符。
    #[test]
    fn every_hub_state_has_a_message() {
        let hub = |phase: HubPhase, failure: HubFailure, remote| HubConnection {
            phase: phase.into(),
            failure: failure.into(),
            remote,
            name: "Studio".into(),
            hub_version: "0.4.0".into(),
            progress_percent: 40,
            attempt: 2,
            ..Default::default()
        };
        let message = |kind: IssueKind, hub: HubConnection, language: Language| {
            let mut status = ShellStatus::default();
            status.node.hub = Some(hub).into();
            let status = with_issue(status, kind, &[], "");
            issue_message(&status.node.issues[0], &status.node, Strings::of(language))
        };
        let failures = [
            HubFailure::Unspecified,
            HubFailure::MissingExecutable,
            HubFailure::Adoption,
            HubFailure::DatabaseInUse,
            HubFailure::LegacyData,
            HubFailure::DatabaseUpgrade,
            HubFailure::DiskSpace,
            HubFailure::Rejected,
        ];
        for language in Language::ALL {
            for phase in [HubPhase::Adopting, HubPhase::UpgradingDatabase, HubPhase::Restarting, HubPhase::Incompatible]
            {
                let text = message(IssueKind::HubProcess, hub(phase, HubFailure::Unspecified, false), language);
                assert!(!text.contains('{'), "{text}");
            }
            for failure in failures {
                let text = message(IssueKind::HubProcess, hub(HubPhase::Failed, failure, false), language);
                assert!(!text.contains('{') && !text.is_empty(), "{text}");
            }
            for phase in [
                HubPhase::Unreachable,
                HubPhase::NeedsPairing,
                HubPhase::IdentityChanged,
                HubPhase::Incompatible,
                HubPhase::Connected,
            ] {
                let text = message(IssueKind::HubConnection, hub(phase, HubFailure::Unspecified, true), language);
                assert!(!text.contains('{'), "{text}");
            }
        }
        let restarting = hub(HubPhase::Restarting, HubFailure::Unspecified, false);
        assert_eq!(
            message(IssueKind::HubProcess, restarting, Language::En),
            "Can't connect to Amai Hub. Restarting (attempt 2)."
        );
        let upgrading = hub(HubPhase::UpgradingDatabase, HubFailure::Unspecified, false);
        assert!(message(IssueKind::HubProcess, upgrading, Language::En).contains("(40%)"));
        let unreachable = hub(HubPhase::Unreachable, HubFailure::Unspecified, true);
        assert!(message(IssueKind::HubConnection, unreachable, Language::En).contains("“Studio”"));
        let outdated = hub(HubPhase::Connected, HubFailure::Unspecified, true);
        assert!(message(IssueKind::HubConnection, outdated, Language::En).contains("“Studio” is too old"));
    }

    #[test]
    fn data_from_an_old_version_blocks_recording() {
        let mut status = status(RecordingState::Paused);
        status.node.hub = Some(HubConnection {
            phase: HubPhase::Failed.into(),
            failure: HubFailure::LegacyData.into(),
            ..Default::default()
        })
        .into();
        let status = with_issue(status, IssueKind::HubProcess, &[IssueAction::OpenDownloads], "");
        let rows = menu(&status, &UpdateState::default());
        assert_eq!(command_titled(&rows, "Resume Recording"), Some((Command::SetRecording(true), false)));
        assert_eq!(command_titled(&rows, "Open Downloads Page…"), Some((Command::OpenDownloads, true)));
    }

    #[test]
    fn updates_are_offered_at_the_top_and_can_be_retried_after_a_failure() {
        let status = status(RecordingState::Running);
        let mut update = UpdateState { available: Some("0.6.0".into()), can_install: true, ..Default::default() };
        assert!(texts(&menu(&status, &update)).starts_with(&["Update to v0.6.0", "-", "Amai is recording"]));

        update.failure = Some(UpdateFailure { version: "0.6.0".into(), detail: "disk full".into() });
        assert!(texts(&menu(&status, &update)).starts_with(&[
            "⚠︎ Couldn't update to v0.6.0: disk full",
            "Open Download Page",
            "Dismiss",
            "Update to v0.6.0",
            "-",
        ]));
        update.failure = Some(UpdateFailure { version: "0.6.0".into(), detail: String::new() });
        assert_eq!(texts(&menu(&status, &update))[0], "⚠︎ Couldn't update to v0.6.0");

        // 正在下载：不能再点。
        (update.is_installing, update.failure) = (true, None);
        let rows = menu(&status, &update);
        assert_eq!(rows[0], Row::Text("Updating to v0.6.0…".into()));
        assert!(!texts(&rows).contains(&"Update to v0.6.0"));
    }
}
