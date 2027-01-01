//! 应用用哪一个 Agent：安装、启用、配对、移除，改它的设置，以及这些记在哪里。
//!
//! 对着假的 Agent。"装在这台设备上的程序"是一个 shell 脚本，不会登记后台服务。
#![cfg(unix)]

mod agent_support;
mod hub_support;

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use agent_support::{quick, serve_tls, until};
use amai_contract::node as pb;
use amai_node_core::agent::testing::{FakeAgent, PAIRING_CODE};
use amai_node_core::agent::types::Choice;
use amai_node_core::agent::{Agent, Answering, Attachment, LocalAgent, Outgoing};
use amai_node_core::hub::auth::PairingCode;
use amai_node_core::hub::testing::MemorySecrets;
use amai_node_core::node::agent::{ChosenAgent, ChosenAgentOptions};
use amai_node_core::node::shell::RecordingShell;
use amai_node_core::preferences::{MemoryPreferences, PreferenceStore, keys};
use pb::AgentProblemKind as Kind;
use serde_json::json;

const WRONG_CODE: &str = "AAAA-2222";

/// 应用在几次运行之间留着的东西。
struct Device {
    preferences: Arc<MemoryPreferences>,
    secrets: MemorySecrets,
    shell: Arc<RecordingShell>,
    local: Option<LocalAgent>,
}

impl Device {
    fn new(local: Option<LocalAgent>) -> Self {
        Self { preferences: Arc::default(), secrets: MemorySecrets::default(), shell: Arc::default(), local }
    }

    fn open(&self) -> Arc<ChosenAgent> {
        let options = ChosenAgentOptions {
            local: self.local.clone(),
            preferences: self.preferences.clone(),
            secrets: Arc::new(self.secrets.clone()),
            secret_service: "com.amai.node-test.agent".into(),
            device_name: "Desk".into(),
            local_addresses: Arc::new(|| vec!["192.0.2.7".into(), "fd00::7".into()]),
            shell: self.shell.clone(),
        };
        let chosen = ChosenAgent::new(Agent::new(quick(), Duration::from_secs(5)), options);
        chosen.start();
        chosen
    }

    fn saved(&self) -> Option<serde_json::Value> {
        self.preferences.data(keys::AGENT).map(|data| serde_json::from_slice(&data).unwrap())
    }
}

/// 附带的程序：记下怎样被调用，不做别的。
fn with_program(mut local: LocalAgent, directory: &Path) -> LocalAgent {
    let program = directory.join("amai-agent");
    let calls = directory.join("calls");
    let script =
        format!("#!/bin/sh\n[ \"$1\" = --version ] && echo v9.0.0 && exit\necho \"$@\" >> '{}'\n", calls.display());
    std::fs::write(&program, script).unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
    local.bundled = Some(program);
    local
}

fn kind(problem: Option<&pb::AgentProblem>) -> Option<Kind> {
    problem.and_then(|problem| problem.kind.as_known())
}

async fn until_status(chosen: &ChosenAgent, status: pb::AgentStatus) {
    until(&format!("{status:?}"), || chosen.state().status.as_known() == Some(status)).await;
}

#[tokio::test]
async fn an_agent_the_user_runs_on_this_device_is_used_as_it_is() {
    let agent = FakeAgent::start().await;
    let device = Device::new(Some(agent.local()));
    let chosen = device.open();
    let state = chosen.state();
    assert_eq!(state.status.as_known(), Some(pb::AgentStatus::NotSetUp));
    assert!(state.platform_supported && !state.can_install && !state.local);

    chosen.install().await;
    until_status(&chosen, pb::AgentStatus::Connected).await;
    let state = chosen.state();
    assert!(state.local && state.enabled && !state.working && state.problem.is_unset());
    assert_eq!((state.place.as_str(), device.saved()), ("Studio", Some(json!({ "isEnabled": true, "machine": "" }))));
    let settings = state.settings.into_option().unwrap();
    let logins: Vec<_> = settings.backends.iter().map(|backend| backend.login.as_known().unwrap()).collect();
    assert_eq!(logins, [pb::BackendLogin::Own, pb::BackendLogin::Shared, pb::BackendLogin::None]);

    // 停用不停止用户自己运行的，也还记得它；再打开应用时照旧。
    chosen.set_enabled(false).await;
    until_status(&chosen, pb::AgentStatus::Disabled).await;
    let chosen = device.open();
    assert_eq!(chosen.state().status.as_known(), Some(pb::AgentStatus::Disabled));
    chosen.set_enabled(true).await;
    until_status(&chosen, pb::AgentStatus::Connected).await;
    agent.stop();
    until_status(&chosen, pb::AgentStatus::Offline).await;
    assert_eq!(kind(chosen.state().status_problem.as_option()), Some(Kind::Unreachable));

    chosen.forget().await;
    until_status(&chosen, pb::AgentStatus::NotSetUp).await;
    assert_eq!(device.saved(), None);
}

#[tokio::test]
async fn the_bundled_agent_is_installed_stopped_and_started_again() {
    let agent = FakeAgent::start().await;
    let directory = tempfile::tempdir().unwrap();
    let device = Device::new(Some(with_program(agent.local(), directory.path())));
    // 由应用安装过的：不当作用户自己运行的。
    let local = device.local.clone().unwrap();
    local.install().await.unwrap();
    let chosen = device.open();
    chosen.install().await;
    until_status(&chosen, pb::AgentStatus::Connected).await;
    chosen.set_enabled(false).await;
    chosen.set_enabled(true).await;
    chosen.forget().await;
    let calls = std::fs::read_to_string(directory.path().join("calls")).unwrap();
    let services: Vec<_> = calls.lines().map(|line| line.split_whitespace().last().unwrap()).collect();
    assert_eq!(services, ["install", "install", "uninstall", "install", "uninstall"]);

    // 没有附带、也没有在运行。
    agent.stop();
    let mut bare = agent.local();
    bare.home = directory.path().join("nothing");
    let chosen = Device::new(Some(bare)).open();
    chosen.install().await;
    let state = chosen.state();
    assert_eq!(
        (kind(state.problem.as_option()), state.status.as_known()),
        (Some(Kind::NotBundled), Some(pb::AgentStatus::NotSetUp))
    );
}

#[tokio::test]
async fn pairing_with_an_agent_on_another_machine() {
    let agent = FakeAgent::start().await;
    let address = serve_tls(&agent).await;
    let device = Device::new(None);
    let chosen = device.open();
    let pairing = || chosen.state().pairing.into_option().unwrap();
    let step = || pairing().step.as_known().unwrap();
    assert!(!chosen.state().platform_supported);

    chosen.request_pairing(&address).await;
    assert!(chosen.state().pairing.is_unset(), "nobody asked for it yet");
    chosen.begin_pairing();
    chosen.request_pairing("not an address").await;
    assert_eq!(
        (step(), kind(pairing().problem.as_option())),
        (pb::AgentPairingStep::Address, Some(Kind::InvalidAddress))
    );
    chosen.request_pairing("127.0.0.1:1").await;
    assert_eq!((step(), kind(pairing().problem.as_option())), (pb::AgentPairingStep::Address, Some(Kind::Unreachable)));

    chosen.request_pairing(&format!(" {address} ")).await;
    assert_eq!((step(), pairing().address), (pb::AgentPairingStep::Code, address.clone()));
    // 已经在等验证码：打开配对页不重新开始。
    chosen.begin_pairing();
    chosen.submit_pairing_code(PairingCode::new(WRONG_CODE)).await;
    let problem = pairing().problem.into_option().unwrap();
    assert_eq!(
        (step(), problem.kind.as_known(), problem.attempts_left),
        (pb::AgentPairingStep::Code, Some(Kind::WrongCode), 2)
    );
    chosen.submit_pairing_code(PairingCode::new(WRONG_CODE)).await;
    chosen.submit_pairing_code(PairingCode::new(WRONG_CODE)).await;
    assert_eq!(
        (step(), kind(pairing().problem.as_option())),
        (pb::AgentPairingStep::Address, Some(Kind::TooManyWrongCodes))
    );

    // 别的设备请求了配对，这一次的作废。
    chosen.request_pairing(&address).await;
    amai_node_core::agent::Pairing::request(&address, "another").await.unwrap();
    chosen.submit_pairing_code(PairingCode::new(PAIRING_CODE)).await;
    assert_eq!((step(), kind(pairing().problem.as_option())), (pb::AgentPairingStep::Address, Some(Kind::Expired)));

    chosen.request_pairing(&address).await;
    chosen.cancel_pairing();
    assert!(chosen.state().pairing.is_unset());

    chosen.begin_pairing();
    chosen.request_pairing(&address).await;
    chosen.submit_pairing_code(PairingCode::new(PAIRING_CODE)).await;
    assert!(chosen.state().pairing.is_unset());
    until_status(&chosen, pb::AgentStatus::Connected).await;
    let state = chosen.state();
    assert!(!state.local && state.enabled && state.reachable_addresses.is_empty() && state.place == "Studio");
    let saved = device.saved().unwrap();
    assert_eq!((&saved["machine"], &saved["remote"]["address"]), (&json!("Studio"), &json!(address)));
    let token = String::from_utf8(device.secrets.only().unwrap()).unwrap();
    assert!(!token.is_empty() && !saved.to_string().contains(&token));

    // 再打开应用：令牌从凭据存储里读出来。
    chosen.stop();
    let chosen = device.open();
    until_status(&chosen, pb::AgentStatus::Connected).await;
    chosen.remember_hub("https://192.0.2.1:7716/mcp").unwrap();
    // 与同一个 Agent 重新配对：它怎样连着 Amai 不变。
    chosen.begin_pairing();
    assert_eq!(chosen.state().pairing.into_option().unwrap().address, address);
    chosen.request_pairing(&address).await;
    chosen.submit_pairing_code(PairingCode::new(PAIRING_CODE)).await;
    assert_eq!(chosen.connection().unwrap().hub.as_deref(), Some("https://192.0.2.1:7716/mcp"));
    until_status(&chosen, pb::AgentStatus::Connected).await;

    // 移除之后那台机器不再接受这台设备，令牌也不留。
    let before = agent.paired_clients();
    chosen.forget().await;
    assert_eq!((agent.paired_clients(), device.secrets.only(), device.saved()), (before - 1, None, None));
}

#[tokio::test]
async fn a_pairing_that_cannot_be_saved_leaves_nothing_behind() {
    let agent = FakeAgent::start().await;
    let address = serve_tls(&agent).await;
    let device = Device::new(None);
    let chosen = device.open();
    chosen.begin_pairing();
    chosen.request_pairing(&address).await;
    device.preferences.refuse_changes();
    chosen.submit_pairing_code(PairingCode::new(PAIRING_CODE)).await;
    let state = chosen.state();
    assert_eq!(state.status.as_known(), Some(pb::AgentStatus::NotSetUp));
    assert_eq!(kind(state.pairing.into_option().unwrap().problem.as_option()), Some(Kind::Failed));
    assert_eq!(agent.paired_clients(), 0);
}

/// 另一台机器换过身份，或不再接受这台设备。
#[tokio::test]
async fn an_agent_that_no_longer_knows_this_device_needs_pairing_again() {
    let agent = FakeAgent::start().await;
    let address = serve_tls(&agent).await;
    let device = Device::new(None);
    let chosen = device.open();
    chosen.begin_pairing();
    chosen.request_pairing(&address).await;
    chosen.submit_pairing_code(PairingCode::new(PAIRING_CODE)).await;
    chosen.stop();
    // 令牌不见了：照样去连，由 Agent 的答复说明。
    let secrets = MemorySecrets::default();
    let chosen = Device { secrets, shell: Arc::default(), local: None, preferences: device.preferences.clone() }.open();
    until_status(&chosen, pb::AgentStatus::NeedsPairing).await;
    assert_eq!(kind(chosen.state().status_problem.as_option()), Some(Kind::Unauthorized));
}

#[tokio::test]
async fn settings_change_one_at_a_time_and_take_effect() {
    let agent = FakeAgent::start().await;
    let chosen = Device::new(Some(agent.local())).open();
    let model =
        pb::AgentSettingsChange { model_backend: "one".into(), model: Some("large".into()), ..Default::default() };
    let refused = chosen.change_settings(model.clone()).await.unwrap_err();
    assert_eq!(refused.kind.as_known(), Some(Kind::Unreachable));
    chosen.install().await;
    until_status(&chosen, pb::AgentStatus::Connected).await;

    let changing = tokio::spawn({
        let (chosen, model) = (chosen.clone(), model.clone());
        async move { chosen.change_settings(model).await }
    });
    until("the change", || chosen.state().changing.is_set()).await;
    assert_eq!(chosen.state().changing.as_option(), Some(&model));
    let other = pb::AgentSettingsChange { default_backend: Some("two".into()), ..Default::default() };
    assert!(chosen.change_settings(other).await.is_err(), "one at a time");
    changing.await.unwrap().unwrap();
    let state = chosen.state();
    assert!(state.changing.is_unset() && state.problem.is_unset());
    assert_eq!(state.settings.as_option().unwrap().backends[0].model, "large");

    let open = pb::AgentSettingsChange { open_to_network: Some(true), ..Default::default() };
    chosen.change_settings(open).await.unwrap();
    let state = chosen.state();
    assert!(state.settings.as_option().unwrap().open_to_network);
    assert_eq!(state.reachable_addresses, ["192.0.2.7", "fd00::7"]);
    let close = pb::AgentSettingsChange { open_to_network: Some(false), ..Default::default() };
    chosen.change_settings(close).await.unwrap();
    assert!(chosen.state().reachable_addresses.is_empty());

    let unknown = pb::AgentSettingsChange { default_backend: Some("nine".into()), ..Default::default() };
    let problem = chosen.change_settings(unknown).await.unwrap_err();
    assert_eq!((problem.kind.as_known(), problem.code.as_str()), (Some(Kind::Refused), "invalid"));
    assert_eq!(chosen.state().problem.as_option(), Some(&problem));
    let expected = json!([{ "models": { "one": "large" } }, { "remote": "0.0.0.0:7718" }, { "remote": "" }]);
    assert_eq!(json!(agent.changes()), expected);
}

/// 在面板里选的：从这段对话的下一个问题起，以后新的对话沿用，应用重新打开也是。
#[tokio::test]
async fn what_answers_is_chosen_in_a_conversation_and_kept_for_the_next() {
    let agent = FakeAgent::start().await;
    let device = Device::new(Some(agent.local()));
    let chosen = device.open();
    let answering = |chosen: &ChosenAgent| {
        let Answering { backend, model, permissions, .. } = chosen.agent().chat().answering;
        [backend, model, permissions]
    };
    let permissions = |value: &str| Choice { permissions: Some(value.into()), ..Choice::default() };
    let model = |backend: &str, model: &str| Choice {
        backend: Some(backend.into()),
        model: Some(model.into()),
        ..Choice::default()
    };
    assert_eq!(answering(&chosen), ["", "", ""], "nothing is known yet");
    chosen.install().await;
    until_status(&chosen, pb::AgentStatus::Connected).await;
    assert_eq!(answering(&chosen), ["one", "", "approve-reads"]);

    // 还没有问过。
    chosen.choose(permissions("auto")).await.unwrap();
    chosen.choose(model("two", "tiny")).await.unwrap();
    assert_eq!(answering(&chosen), ["two", "tiny", "auto"]);
    chosen.agent().send(Outgoing::new("hello"), async { Attachment::default() }).await.unwrap();
    until("the answer", || !chosen.agent().is_busy()).await;
    let session = chosen.agent().chat().session.unwrap();
    assert_eq!([session.backend, session.model, session.permissions], ["two", "tiny", "auto"]);

    // 问过之后换：Agent 上的这个会话跟着换。都不问的只有这一段。
    chosen.choose(model("one", "small")).await.unwrap();
    chosen.choose(permissions("approve-all")).await.unwrap();
    assert_eq!(answering(&chosen), ["one", "small", "approve-all"]);
    let saved = chosen.agent().client().unwrap().sessions(1).await.unwrap().remove(0);
    assert_eq!([saved.backend, saved.model, saved.permissions], ["one", "small", "approve-all"]);
    chosen.start_new();
    assert_eq!(answering(&chosen), ["one", "small", "auto"]);
    let reopened = device.open();
    until_status(&reopened, pb::AgentStatus::Connected).await;
    assert_eq!(answering(&reopened), ["one", "small", "auto"]);

    // 选过的用不了时用缺省的；刚在设置里改过的照设置。
    chosen.choose(model("two", "")).await.unwrap();
    agent.configure(|settings| settings["backends"][1]["login"] = "none".into());
    chosen.agent().refresh_settings().await.unwrap();
    assert_eq!(answering(&chosen), ["one", "", "auto"]);
    assert_eq!(chosen.cannot_ask(), None);
    agent.configure(|settings| settings["backends"][1]["login"] = "own".into());
    chosen.agent().refresh_settings().await.unwrap();
    assert_eq!(answering(&chosen), ["two", "", "auto"]);
    let change = pb::AgentSettingsChange { permissions: Some("deny-all".into()), ..Default::default() };
    chosen.change_settings(change).await.unwrap();
    assert_eq!(answering(&chosen), ["two", "", "deny-all"]);
    let change = pb::AgentSettingsChange { default_backend: Some("one".into()), ..Default::default() };
    chosen.change_settings(change).await.unwrap();
    assert_eq!(answering(&chosen), ["one", "", "deny-all"]);

    let models = chosen.models("one").await.unwrap();
    assert_eq!((models.default.as_str(), models.models[1].name.as_str()), ("large", "Small"));
    assert_eq!(chosen.models("two").await.unwrap_err().code, "login_required");

    // 旧的 Agent 不认识这些：选过的不发给它。
    chosen.choose(permissions("auto")).await.unwrap();
    agent.configure(|settings| {
        for backend in settings["backends"].as_array_mut().unwrap() {
            backend.as_object_mut().unwrap().remove("auto");
        }
    });
    chosen.agent().refresh_settings().await.unwrap();
    assert!(!chosen.state().settings.as_option().unwrap().selectable);
    assert_eq!(answering(&chosen), ["one", "", "deny-all"]);
}

/// 思考强度跟着执行层：换模型时还在，换执行层就用那边的缺省。
#[tokio::test]
async fn effort_is_chosen_with_the_model() {
    let agent = FakeAgent::start().await;
    let device = Device::new(Some(agent.local()));
    let chosen = device.open();
    chosen.install().await;
    until_status(&chosen, pb::AgentStatus::Connected).await;
    let effort = |chosen: &ChosenAgent| chosen.agent().chat().answering.effort;
    let choose = |backend: Option<&str>, effort: Option<&str>| Choice {
        backend: backend.map(str::to_owned),
        model: backend.map(|_| String::new()),
        effort: effort.map(str::to_owned),
        ..Choice::default()
    };
    let models = chosen.models("one").await.unwrap();
    let levels =
        |model: usize| models.models[model].efforts.iter().map(|effort| effort.id.as_str()).collect::<Vec<_>>();
    assert_eq!((levels(0), levels(1).len()), (vec!["low", "medium", "high"], 0));
    assert_eq!(models.models[0].default_effort, "medium");

    chosen.choose(choose(None, Some("high"))).await.unwrap();
    chosen.agent().send(Outgoing::new("hello"), async { Attachment::default() }).await.unwrap();
    until("the answer", || !chosen.agent().is_busy()).await;
    assert_eq!(chosen.agent().chat().session.unwrap().effort, "high");
    chosen.choose(choose(Some("one"), None)).await.unwrap();
    assert_eq!(effort(&chosen), "high");
    let reopened = device.open();
    until_status(&reopened, pb::AgentStatus::Connected).await;
    assert_eq!(effort(&reopened), "high");
    chosen.choose(choose(Some("two"), None)).await.unwrap();
    assert_eq!(effort(&chosen), "");
    chosen.start_new();
    assert_eq!(effort(&chosen), "");
    chosen.choose(choose(Some("one"), Some("low"))).await.unwrap();
    assert_eq!(effort(&chosen), "low");
}

#[tokio::test]
async fn a_backend_is_set_up_and_becomes_the_default_when_the_old_one_does_not_work() {
    let agent = FakeAgent::start().await;
    let device = Device::new(Some(agent.local()));
    let chosen = device.open();
    assert!(!chosen.set_up_backend("three") && !chosen.submit_backend_code("x"));
    agent.configure(|settings| settings["backends"][0]["login"] = "none".into());
    chosen.install().await;
    until_status(&chosen, pb::AgentStatus::Connected).await;
    assert_eq!(chosen.cannot_ask().unwrap().code, "login_required");

    let open = |here: bool| json!({ "type": "open", "url": "https://example.com/login", "code": "AB-CD", "here": here, "paste": true });
    agent.set_setup(vec![
        json!({ "type": "progress", "text": "added 12 packages" }),
        open(false),
        json!({ "type": "done" }),
    ]);
    assert!(chosen.set_up_backend("two") && !chosen.set_up_backend("three"));
    until("the login page", || chosen.state().backend_setup.as_option().is_some_and(|setup| setup.asks_for_code)).await;
    let setup = chosen.state().backend_setup.into_option().unwrap();
    assert_eq!((setup.backend.as_str(), setup.progress.as_str()), ("two", "added 12 packages"));
    assert_eq!((setup.page_url.as_str(), setup.page_code.as_str()), ("https://example.com/login", "AB-CD"));
    assert_eq!(device.shell.take_calls(), ["open https://example.com/login"]);
    assert!(chosen.submit_backend_code(" from the page "));
    until("the end", || chosen.state().backend_setup.is_unset()).await;
    assert_eq!(agent.submitted().last().unwrap(), "from the page");
    assert_eq!(chosen.state().settings.as_option().unwrap().default_backend, "two");
    assert_eq!(chosen.cannot_ask(), None);

    // Agent 那台机器上已经打开了的不再打开；放弃之后可以重新开始；失败的原因留着。
    agent.set_setup(vec![open(true)]);
    assert!(chosen.set_up_backend("three"));
    until("the login page", || chosen.state().backend_setup.as_option().is_some_and(|setup| setup.asks_for_code)).await;
    assert!(device.shell.take_calls().is_empty());
    chosen.cancel_backend_setup();
    assert!(chosen.state().backend_setup.is_unset());
    agent.set_setup(vec![json!({ "type": "error", "error": { "code": "timeout", "message": "too slow" } })]);
    assert!(chosen.set_up_backend("three"));
    until("the end", || chosen.state().backend_setup.is_unset()).await;
    assert_eq!(chosen.state().problem.as_option().unwrap().code, "timeout");
    assert_eq!(chosen.state().settings.as_option().unwrap().default_backend, "two");
}
