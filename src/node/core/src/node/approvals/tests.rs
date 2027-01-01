use std::sync::atomic::Ordering;

use buffa::Message;
use hub::device_operation::Action;
use hub::input_action::Input;

use super::*;
use crate::agent::testing::FakeAgent;
use crate::hub::auth::LocalTokenAuthenticator;
use crate::hub::testing::local_endpoint;
use crate::instance::LocalEndpoint;
use crate::node::assistant::testing::{Fixture, until};

fn approvals(fixture: &Fixture) -> Arc<Approvals> {
    let nowhere = local_endpoint(&LocalEndpoint::Socket("/nowhere".into()));
    let hub = HubClient::new(nowhere, Arc::new(LocalTokenAuthenticator::new("/nowhere".as_ref())));
    Approvals::new(fixture.chosen.clone(), fixture.assistant.clone(), hub, fixture.shell.clone())
}

fn approval(id: &str, action: Option<Action>) -> hub::DeviceApproval {
    let operation = hub::DeviceOperation { id: "op".into(), action, ..Default::default() };
    hub::DeviceApproval { id: id.into(), operation: Some(operation).into(), ..Default::default() }
}

fn run() -> hub::RunAction {
    hub::RunAction { command: "make".into(), ..Default::default() }
}

/// 以后的版本加了一个字段。
fn newer<M: Message + Default>(message: M) -> M {
    const FIELD_99: [u8; 3] = [0x98, 0x06, 0x01];
    let newer = M::decode_from_slice(&[&message.encode_to_vec()[..], &FIELD_99].concat()).unwrap();
    // 再经过一次编解码也还在：Hub 与这里之间就是这样。
    M::decode_from_slice(&newer.encode_to_vec()).unwrap()
}

#[test]
fn only_what_can_be_shown_completely_can_be_allowed() {
    let input = |input: Input| hub::InputAction { input: Some(input), ..Default::default() };
    let click = || hub::ClickInput { x: 1, y: 2, button: hub::PointerButton::Left.into(), ..Default::default() };
    let (text, key) = (|| hub::TypeInput { text: "hi".into(), ..Default::default() }, hub::KeyInput::default);
    let open = || hub::OpenAction { application: "Finder".into(), ..Default::default() };

    let known: [Action; 8] = [
        hub::ReadContextAction::default().into(),
        hub::ReadScreenAction::default().into(),
        open().into(),
        run().into(),
        input(click().into()).into(),
        input(text().into()).into(),
        input(key().into()).into(),
        input(hub::ScrollInput::default().into()).into(),
    ];
    for action in known {
        assert!(is_fully_known(&approval("a", Some(action.clone()))), "{action:?}");
    }

    // 每一种操作、每一种输入里多出来的一个字段。
    let newer_actions: [Action; 11] = [
        newer(hub::ReadContextAction::default()).into(),
        newer(hub::ReadScreenAction::default()).into(),
        newer(open()).into(),
        newer(run()).into(),
        newer(input(click().into())).into(),
        input(newer(click()).into()).into(),
        input(newer(text()).into()).into(),
        input(newer(key()).into()).into(),
        input(newer(hub::ScrollInput::default()).into()).into(),
        // 不认识的按键，与完全不认识的一种输入。
        input(hub::ClickInput { button: buffa::EnumValue::Unknown(9), ..click() }.into()).into(),
        newer(hub::InputAction::default()).into(),
    ];
    for action in newer_actions {
        assert!(!is_fully_known(&approval("a", Some(action.clone()))), "{action:?}");
    }

    // 批准本身、操作这一层，不认识的一种操作，以及根本没有操作。
    assert!(!is_fully_known(&newer(approval("a", Some(run().into())))));
    let operation = approval("a", Some(run().into())).operation.into_option().unwrap();
    let nested = hub::DeviceApproval { operation: Some(newer(operation)).into(), ..Default::default() };
    assert!(!is_fully_known(&nested));
    assert!(!is_fully_known(&approval("a", None)));
    assert!(!is_fully_known(&hub::DeviceApproval::default()));
}

#[tokio::test]
async fn what_cannot_be_shown_can_only_be_denied() {
    let fixture = Fixture::new(None);
    let approvals = approvals(&fixture);
    approvals.update(|devices| devices.approvals = vec![approval("known", Some(run().into())), approval("new", None)]);
    let current = approvals.current().approvals;
    assert_eq!(current.iter().map(|one| one.unknown_content).collect::<Vec<_>>(), [false, true]);

    let code = async |id: &str, choice| approvals.decide(id, choice).await.unwrap_err().code;
    for choice in [pb::ApprovalChoice::Once, pb::ApprovalChoice::Longer] {
        assert_eq!(code("new", choice).await, ErrorCode::FailedPrecondition);
    }
    // 能送的送出去了，只是这里没有 Hub。
    assert_eq!(code("new", pb::ApprovalChoice::Deny).await, ErrorCode::Unavailable);
    assert_eq!(code("known", pb::ApprovalChoice::Once).await, ErrorCode::Unavailable);
    // 不在列表里：看着 Hub 时说明已经有了结果，没有看着时决定没有送到。
    assert_eq!(code("gone", pb::ApprovalChoice::Once).await, ErrorCode::Unavailable);
    approvals.is_hub_watched.store(true, Ordering::Relaxed);
    approvals.decide("gone", pb::ApprovalChoice::Once).await.unwrap();

    let lease = |capability| hub::DeviceLease { capability, ..Default::default() };
    approvals.update(|devices| {
        let open = hub::DeviceCapability::DEVICE_CAPABILITY_OPEN;
        devices.leases = vec![lease(open.into()), lease(buffa::EnumValue::Unknown(9)), lease(Default::default())];
    });
    assert_eq!(approvals.current().leases.len(), 1);
}

#[tokio::test]
async fn the_panel_is_shown_once_for_each_new_question() {
    let fixture = Fixture::new(None);
    let approvals = approvals(&fixture);
    tokio::spawn(approvals.clone().show_panel());
    let pause = || tokio::time::sleep(Duration::from_millis(20));
    let waiting = |ids: &[&str]| {
        let ids = ids.iter().map(|id| approval(id, Some(run().into()))).collect();
        approvals.update(|devices| devices.approvals = ids);
    };
    pause().await;
    assert!(fixture.shell.take_calls().is_empty());
    waiting(&["a"]);
    pause().await;
    assert_eq!(fixture.shell.take_calls(), ["show panel for approvals"]);
    // 同样的一项又来一次、少了一项，都不再弹出。
    waiting(&["a"]);
    pause().await;
    assert!(fixture.shell.take_calls().is_empty());
    waiting(&["a", "b"]);
    pause().await;
    assert_eq!(fixture.shell.take_calls(), ["show panel for approvals"]);
    waiting(&["b"]);
    pause().await;
    assert!(fixture.shell.take_calls().is_empty());
    waiting(&[]);
    pause().await;
    assert_eq!(fixture.shell.take_calls(), ["approvals settled"]);
}

/// 由 Agent 决定的设备（ADR-0033）：说的是要在哪台设备上做，不是 Agent 所在的机器。
#[test]
fn a_question_names_the_device_it_is_about() {
    let machine = |approval: serde_json::Value| {
        let approval = serde_json::from_value(approval).unwrap();
        let question = Question { session: "s".into(), prompt: String::new(), approval };
        let Some(pb::pending_approval::Source::Agent(source)) = agent_approval(question, "Air", None).source else {
            panic!("from the agent")
        };
        source.machine
    };
    let expires = "2027-01-01T10:00:00Z";
    assert_eq!(machine(serde_json::json!({ "id": "1", "title": "ls", "expires": expires })), "Air");
    assert_eq!(
        machine(serde_json::json!({ "id": "1", "title": "ls", "machine": "Studio", "expires": expires })),
        "Studio"
    );
}

#[tokio::test]
async fn questions_of_the_agent_are_answered_with_their_own_choices() {
    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    let approvals = approvals(&fixture);
    fixture.assistant.ask("RUN make".into()).await;
    until("a question", || !approvals.current().approvals.is_empty()).await;
    let asked = || {
        let approval = approvals.current().approvals.remove(0);
        let Some(pb::pending_approval::Source::Agent(source)) = approval.source else { panic!("from the agent") };
        (approval.id, *source)
    };
    let (_, shown) = asked();
    assert_eq!((shown.title.as_str(), shown.kind.as_str(), shown.machine.as_str()), ("make", "execute", "Studio"));
    assert_eq!((shown.detail.as_str(), shown.other_question.as_str()), ("command: make", ""));
    assert!(shown.grant.contains("make"));
    // 面板里换了别的对话：说明是哪一问的。
    fixture.assistant.start_new();
    let (id, elsewhere) = asked();
    assert_eq!(elsewhere.other_question, "RUN make");
    approvals.decide(&id, pb::ApprovalChoice::Longer).await.unwrap();
    until("the answer", || approvals.current().approvals.is_empty()).await;

    // 这一会话里不再问；另一条命令还问。
    let session = fixture.assistant.conversations("").await.remove(0).id;
    until("the end", || !fixture.chosen.agent().is_running(&session)).await;
    fixture.assistant.open(&session, false).await.unwrap();
    fixture.assistant.ask("RUN make".into()).await;
    fixture.idle().await;
    fixture.assistant.ask("RUN rm".into()).await;
    until("a question", || !approvals.current().approvals.is_empty()).await;
    approvals.decide(&asked().0, pb::ApprovalChoice::Deny).await.unwrap();
    fixture.idle().await;
    let answers: Vec<_> =
        fixture.chosen.agent().chat().exchanges.iter().map(|exchange| exchange.answer.clone()).collect();
    assert_eq!(answers, ["run allowed", "run allowed", "run refused"]);
}
