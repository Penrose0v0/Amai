//! 与 Amai Agent 的对话、连接、设置与配对。对着假的 Agent 运行；给出真的 amai-agent 时换成它（见 `agent_support`）。

mod agent_support;
mod hub_support;

use std::time::Duration;

use agent_support::{Panel, Server, pairs, until};
use amai_node_core::agent::types::{Answer, Choice, SettingsChange, ToolStatus};
use amai_node_core::agent::{
    AgentClient, AgentEndpoint, AgentError, AgentStatus, Attachment, ExchangeStatus, Image, NewFile, Outgoing, Pairing,
    SendError, Token,
};
use amai_node_core::hub::auth::PairingCode;
use amai_node_core::hub::endpoint::RemoteHubAddress;
use bytes::Bytes;
use tokio::time::sleep;

use ExchangeStatus::{Complete, Interrupted, Running, Sending, Waiting};

/// 一个像素的 PNG。
const PIXEL: &[u8] = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x01\0\0\0\x01\x08\x06\0\0\0\x1f\x15\xc4\x89";

const MOMENT: Duration = Duration::from_millis(200);

#[tokio::test(flavor = "multi_thread")]
async fn asking_again_regenerating_and_coming_back() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    let agent = &panel.0;
    // 真的 Agent 还在启动：等它。
    let attach = async {
        assert_eq!(panel.statuses(), [Sending]);
        Attachment { context: "Active app: Preview".into(), images: Vec::new() }
    };
    agent.send(Outgoing::new("SEEN Active app: Preview"), attach).await.unwrap();
    panel.idle().await;
    assert_eq!(panel.texts(), pairs(&[("SEEN Active app: Preview", "yes")]));
    panel.ask("第二个").await;
    assert_eq!(panel.statuses(), [Complete, Complete]);
    let before = agent.chat();

    panel.retry("again").await.unwrap();
    panel.idle().await;
    let expected = pairs(&[("SEEN Active app: Preview", "yes"), ("again", "echo: again")]);
    assert_eq!(panel.texts(), expected);
    let after = agent.chat();
    assert_eq!(after.exchanges[0].id, before.exchanges[0].id);
    assert_ne!(after.exchanges[1].id, before.exchanges[1].id);

    agent.start_new();
    assert!(agent.chat().exchanges.is_empty() && agent.chat().session.is_none());
    let image = Image { mime: "image/jpeg", data: Bytes::from_static(&[1, 2, 3]) };
    let attach = async { Attachment { context: String::new(), images: vec![image] } };
    agent.send(Outgoing::new("LOOK"), attach).await.unwrap();
    panel.idle().await;
    assert_eq!(panel.texts(), pairs(&[("LOOK", "sees image/jpeg of 3 bytes")]));
    assert_ne!(agent.chat().session.unwrap().id, before.session.as_ref().unwrap().id);
    let listed = agent.client().unwrap().sessions(10).await.unwrap();
    assert_eq!(
        listed.iter().map(|session| session.title.as_str()).collect::<Vec<_>>(),
        ["LOOK", "SEEN Active app: Preview"]
    );
    agent.open(before.session.unwrap()).await.unwrap();
    assert_eq!(panel.texts(), expected);
    assert!(!agent.chat().is_loading);

    // 停用之后什么都不剩，也发不出去。
    agent.use_endpoint(None);
    assert!(agent.chat().session.is_none() && agent.status() == AgentStatus::Stopped);
    assert_eq!(panel.send("x").await, Err(AgentError::NotConnected.into()));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_running_turn_continues_while_another_conversation_is_shown() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    let agent = &panel.0;
    panel.send("RUN make").await.unwrap();
    let session = agent.chat().session.unwrap();
    panel.question().await;
    agent.start_new();
    assert!(!agent.is_busy() && agent.is_running(&session.id));
    panel.ask("meanwhile").await;
    assert_eq!(panel.texts(), pairs(&[("meanwhile", "echo: meanwhile")]));

    agent.open(session.clone()).await.unwrap();
    assert_eq!((panel.texts(), panel.statuses()), (pairs(&[("RUN make", "")]), vec![Running]));
    let question = panel.question().await;
    assert_eq!((question.session, question.prompt.as_str()), (session.id, "RUN make"));
    assert_eq!((question.approval.title.as_str(), question.approval.kind.as_str()), ("make", "execute"));
    assert!(question.approval.grant.contains("make") && question.approval.expires > jiff::Timestamp::now());
    agent.answer(&question.approval.id, Answer::Once).await.unwrap();
    assert!(agent.questions().is_empty());
    panel.idle().await;
    assert_eq!(panel.texts(), pairs(&[("RUN make", "run allowed")]));
    let tools = &agent.chat().exchanges[0].tools;
    assert_eq!(
        tools.iter().map(|tool| (tool.title.as_str(), tool.status)).collect::<Vec<_>>(),
        [("make", ToolStatus::Completed)]
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn answers_decide_whether_the_operation_runs() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    for (answer, text) in
        [(Answer::Once, "run allowed"), (Answer::Deny, "run refused"), (Answer::Session, "run allowed")]
    {
        panel.send("RUN touch x").await.unwrap();
        let question = panel.question().await;
        panel.0.answer(&question.approval.id, answer).await.unwrap();
        panel.idle().await;
        assert_eq!(panel.texts().last().unwrap().1, text);
    }
    // 刚才允许了本会话，不再询问。
    panel.ask("RUN touch x").await;
    assert_eq!(panel.texts().last().unwrap().1, "run allowed");
}

#[tokio::test(flavor = "multi_thread")]
async fn questions_are_withdrawn_before_they_leave_and_turns_stopped_after() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    let agent = &panel.0;
    panel.ask("first").await;
    // 正在读取屏幕时按了停止。
    for retry in [false, true] {
        let attach = async {
            assert_eq!(panel.texts().last().unwrap().0, "second");
            assert_eq!(panel.texts().len(), if retry { 1 } else { 2 });
            agent.cancel().await.unwrap();
            Attachment::default()
        };
        assert_eq!(agent.send(Outgoing { retry, ..Outgoing::new("second") }, attach).await, Err(SendError::Canceled));
        assert_eq!(panel.texts(), pairs(&[("first", "echo: first")]));
        assert!(!agent.is_busy());
    }

    panel.send("SLEEP").await.unwrap();
    agent.cancel().await.unwrap();
    panel.idle().await;
    assert_eq!(panel.statuses(), [Complete, Interrupted]);
    // 已经发出、还没有开始时按停止：开始之后马上中断。
    server.freeze();
    let sending = tokio::spawn({
        let panel = panel.clone();
        async move { panel.retry("SLEEP").await }
    });
    sleep(MOMENT).await;
    assert!(agent.is_busy());
    agent.cancel().await.unwrap();
    server.unfreeze();
    sending.await.unwrap().unwrap();
    panel.idle().await;
    assert_eq!(panel.statuses(), [Complete, Interrupted]);
    panel.ask("after").await;
    assert_eq!(panel.texts().last().unwrap().1, "echo: after");
}

#[tokio::test(flavor = "multi_thread")]
async fn what_is_in_doubt_when_the_connection_ends_is_settled_after_reconnecting() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    let agent = &panel.0;
    panel.ask("first").await;

    // 发出之后、得到确认之前 Agent 没了：没有到，还给用户。
    server.freeze();
    let sending = tokio::spawn({
        let panel = panel.clone();
        async move { panel.send("lost").await }
    });
    sleep(MOMENT).await;
    server.crash();
    server.restart().await;
    assert_eq!(sending.await.unwrap(), Err(AgentError::Unreachable("closed before it arrived").into()));
    assert_eq!(panel.texts(), pairs(&[("first", "echo: first")]));
    assert!(!agent.is_busy());

    // 执行到一半 Agent 没了：剩下问题，可以重新生成。
    panel.send("RUN make").await.unwrap();
    panel.question().await;
    server.crash();
    until("the question to go", || agent.questions().is_empty()).await;
    server.restart().await;
    panel.idle().await;
    assert_eq!(panel.statuses().last(), Some(&Interrupted));
    assert_eq!(panel.texts().last().unwrap().0, "RUN make");
    panel.retry("SEEN zebra").await.unwrap();
    panel.idle().await;
    assert_eq!(panel.texts(), pairs(&[("first", "echo: first"), ("SEEN zebra", "no")]));
}

#[tokio::test(flavor = "multi_thread")]
async fn another_client_takes_over_a_turn_and_the_first_one_sees_its_end() {
    let server = Server::start().await;
    let (mine, other) = (Panel::new(&server), Panel::new(&server));
    mine.ask("first").await;
    other.connected().await;
    other.0.open(mine.0.chat().session.unwrap()).await.unwrap();
    other.ask("second").await;
    until("the second", || mine.texts() == pairs(&[("first", "echo: first"), ("second", "echo: second")])).await;
    other.retry("third").await.unwrap();
    other.idle().await;
    until("the third", || mine.texts() == pairs(&[("first", "echo: first"), ("third", "echo: third")])).await;

    other.send("SLEEP").await.unwrap();
    until("running", || mine.statuses().last() == Some(&Running)).await;
    assert!(mine.0.is_busy());
    mine.0.cancel().await.unwrap();
    other.idle().await;
    assert_eq!(other.statuses().last(), Some(&Interrupted));

    // 两边同时问：先到的执行，后到的等它，两边看到的一样。
    mine.idle().await;
    server.freeze();
    let sending = |panel: &Panel| {
        let panel = panel.clone();
        tokio::spawn(async move { panel.send("SLEEP").await })
    };
    let (one, two) = (sending(&mine), sending(&other));
    sleep(MOMENT).await;
    server.unfreeze();
    one.await.unwrap().unwrap();
    two.await.unwrap().unwrap();
    for running in [[Running, Waiting].as_slice(), &[Interrupted, Running]] {
        for panel in [&mine, &other] {
            until("both questions", || panel.statuses().ends_with(running)).await;
        }
        mine.0.cancel().await.unwrap();
    }
    for panel in [&mine, &other] {
        panel.idle().await;
        until("the end", || panel.statuses().ends_with(&[Interrupted, Interrupted])).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn what_is_said_during_a_turn_goes_into_it_or_follows_it() {
    let server = Server::start().await;
    let (mine, other) = (Panel::new(&server), Panel::new(&server));
    mine.ask("first").await;
    other.connected().await;
    other.0.open(mine.0.chat().session.unwrap()).await.unwrap();

    mine.send("TAKE").await.unwrap();
    until("the first words", || mine.texts().last().unwrap().1 == "waiting").await;
    let ids = || mine.0.chat().exchanges.iter().map(|exchange| exchange.id).collect::<Vec<_>>();
    let before = ids();
    mine.send("and this").await.unwrap();
    assert!(mine.statuses().len() == 3);
    for panel in [&mine, &other] {
        panel.idle().await;
        // Agent 在中途说的话前面给执行层附一段说明，模拟的执行层一并念出来；对话里留下的问题是原话。
        let expected = pairs(&[("first", "echo: first"), ("TAKE", "waiting")]);
        until("the whole", || {
            let texts = panel.texts();
            texts.len() == 3
                && texts[..2] == expected
                && texts[2].0 == "and this"
                && texts[2].1.starts_with("took: ")
                && texts[2].1.ends_with("and this")
        })
        .await;
        assert_eq!(panel.statuses(), [Complete, Complete, Complete]);
    }
    assert_eq!(ids()[..2], before);

    // 执行层没有理会：结束之后成为下一轮。
    mine.send("SLEEP").await.unwrap();
    mine.send("one").await.unwrap();
    mine.send("two").await.unwrap();
    for panel in [&mine, &other] {
        until("the questions", || panel.statuses().ends_with(&[Running, Waiting, Waiting])).await;
    }
    // 正在执行时不能替换。
    let refused = mine.retry("three").await;
    assert!(matches!(&refused, Err(SendError::Agent(error)) if error.code() == Some("busy")), "{refused:?}");
    mine.0.cancel().await.unwrap();
    for panel in [&mine, &other] {
        let expected = pairs(&[("SLEEP", ""), ("one", "echo: one"), ("two", "echo: two")]);
        until("the answers", || panel.texts().ends_with(&expected) && !panel.0.is_busy()).await;
        assert!(panel.statuses().ends_with(&[Interrupted, Complete, Complete]));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn files_go_along_and_stay_with_the_question() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    let agent = &panel.0;
    panel.connected().await;
    let here = |name: &str, data: &[u8]| NewFile::Here { name: name.into(), data: Bytes::copy_from_slice(data) };
    let files = vec![here("a b.png", PIXEL), here("notes.txt", b"synthetic")];
    panel.say(Outgoing { files, ..Outgoing::new("LOOK") }).await.unwrap();
    panel.idle().await;
    let answer = format!("sees image/png of {} bytes", PIXEL.len());
    assert_eq!(panel.texts(), pairs(&[("LOOK", &answer)]));
    let session = agent.chat().session.unwrap();
    let kept = agent.chat().exchanges[0].files.clone();
    let names: Vec<_> = kept.iter().map(|file| (file.name.as_str(), file.size)).collect();
    assert_eq!(names, [("a b.png", PIXEL.len() as u64), ("notes.txt", 9)]);
    let client = agent.client().unwrap();
    assert_eq!(client.file(&session.id, &kept[0].id).await.unwrap().body(), PIXEL);

    // 改了问题，留下其中一个；重新打开之后也在。
    let only = vec![NewFile::Kept(kept[0].clone())];
    panel.say(Outgoing { text: "LOOK".into(), files: only.clone(), retry: true }).await.unwrap();
    panel.idle().await;
    agent.start_new();
    agent.open(session.clone()).await.unwrap();
    let reopened = agent.chat().exchanges;
    assert_eq!((reopened.len(), &reopened[0].files), (1, &kept[..1].to_vec()));

    // 只有文件也可以。别的会话里的用不了，没有收下就不留在对话里。
    agent.start_new();
    let refused = panel.say(Outgoing { files: only, ..Outgoing::default() }).await;
    assert!(matches!(&refused, Err(SendError::Agent(error)) if error.code() == Some("no_file")), "{refused:?}");
    assert!(agent.chat().exchanges.is_empty());
    panel.say(Outgoing { files: vec![here("only.txt", b"x")], ..Outgoing::default() }).await.unwrap();
    panel.idle().await;
    assert_eq!(client.sessions(1).await.unwrap()[0].title, "only.txt");
}

#[tokio::test(flavor = "multi_thread")]
async fn conversations_are_found_by_what_was_said_and_renamed() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    panel.ask("about zebras & lions").await;
    let id = panel.0.chat().session.unwrap().id;
    panel.0.start_new();
    panel.ask("something else").await;
    let client = panel.0.client().unwrap();
    let found = client.search("lions zebras", 10).await.unwrap();
    assert_eq!(found.iter().map(|found| found.session.id.as_str()).collect::<Vec<_>>(), [id.as_str()]);
    assert!(found[0].excerpt.contains("zebras"), "{found:?}");
    assert_eq!(client.rename_session(&id, "动物 50%").await.unwrap().title, "动物 50%");
    let found = client.search("50%", 10).await.unwrap();
    assert_eq!((found.len(), found[0].excerpt.as_str()), (1, ""));
}

#[tokio::test(flavor = "multi_thread")]
async fn an_unreachable_agent_is_waited_for_a_while() {
    let server = Server::start().await;
    let panel = Panel::patient(&server, Duration::from_millis(400));
    let agent = &panel.0;
    panel.connected().await;
    server.stop();
    until("disconnected", || !agent.is_connected()).await;
    assert!(matches!(panel.send("hello").await, Err(SendError::Agent(AgentError::Unreachable(_)))));
    assert!(!agent.is_busy() && agent.chat().exchanges.is_empty());
    assert!(agent.settings().is_some_and(|settings| !settings.machine.is_empty()));
    assert_eq!(agent.answer("x", Answer::Deny).await, Err(AgentError::NotConnected));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_changed_token_is_reported_and_the_right_one_works_again() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    panel.connected().await;
    let file = server.token_file();
    let token = std::fs::read_to_string(&file).unwrap();
    std::fs::write(&file, "not-the-token-of-this-agent").unwrap();
    let fresh = Panel::new(&server);
    let refused = AgentStatus::Connecting { failure: Some(AgentError::Unauthorized) };
    until("refusal", || fresh.0.status() == refused).await;
    // 要重新配对的等也没有用。
    assert_eq!(fresh.send("x").await, Err(AgentError::Unauthorized.into()));
    std::fs::write(&file, token).unwrap();
    fresh.0.retry_now();
    fresh.connected().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn changed_settings_are_in_effect_when_the_change_returns() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    let agent = &panel.0;
    panel.ask("first").await;
    assert_eq!(agent.settings().unwrap().permissions, "approve-reads");
    let change = SettingsChange {
        default_backend: Some("two".into()),
        permissions: Some("deny-all".into()),
        ..Default::default()
    };
    agent.change(&change).await.unwrap();
    let settings = agent.settings().unwrap();
    assert!(agent.is_connected());
    assert_eq!((settings.permissions.as_str(), settings.default_backend.as_str()), ("deny-all", "two"));
    // 对话接得下去。
    panel.ask("second").await;
    assert_eq!(panel.texts(), pairs(&[("first", "echo: first"), ("second", "echo: second")]));
    assert!(!agent.client().unwrap().amai().await.unwrap().enabled);
    let nonsense = SettingsChange { default_backend: Some("nonsense".into()), ..Default::default() };
    assert!(matches!(agent.change(&nonsense).await, Err(AgentError::Refused(_))));

    panel.send("SLEEP").await.unwrap();
    let change = SettingsChange { permissions: Some("approve-reads".into()), ..Default::default() };
    assert_eq!(agent.change(&change).await.unwrap_err().code(), Some("busy"));
    assert_eq!(agent.refresh_settings().await.unwrap().permissions, "deny-all");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_conversation_goes_on_with_another_model_and_other_permissions() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    let agent = &panel.0;
    panel.connected().await;
    assert!(agent.settings().unwrap().is_selectable());
    let models = agent.client().unwrap().models("one").await.unwrap();
    assert!(models.models.iter().any(|model| model.id == "small"), "{models:?}");

    let permissions = |value: &str| Choice { permissions: Some(value.into()), ..Choice::default() };
    agent.choose(permissions("deny-all")).await.unwrap();
    panel.ask("first").await;
    let id = agent.chat().session.unwrap().id;
    let model = Choice { backend: Some("one".into()), model: Some("small".into()), ..Choice::default() };
    agent.choose(model).await.unwrap();
    panel.ask("second").await;
    let saved = agent.client().unwrap().sessions(1).await.unwrap().remove(0);
    assert_eq!((saved.id, saved.model.as_str(), saved.permissions.as_str()), (id, "small", "deny-all"));
    assert_eq!(panel.texts(), pairs(&[("first", "echo: first"), ("second", "echo: second")]));

    let unknown = Choice { backend: Some("nonsense".into()), model: Some(String::new()), ..Choice::default() };
    assert!(matches!(agent.choose(unknown).await, Err(AgentError::Refused(_))));
    assert_eq!(agent.chat().answering.backend, "one");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_new_conversation_uses_the_session_that_was_prepared() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    let agent = &panel.0;
    let permissions = |value: &str| Choice { permissions: Some(value.into()), ..Choice::default() };
    let listed = async || agent.client().unwrap().sessions(10).await.unwrap();
    let asked = async |text: &str| {
        panel.ask(text).await;
        assert_eq!(panel.statuses().last(), Some(&Complete), "{text}");
        agent.chat().session.unwrap()
    };
    // 准备两次还是同一个；问之前哪里都看不到它。真的 Agent 还在启动：等它。
    agent.get_ready().await.unwrap();
    agent.get_ready().await.unwrap();
    assert!(agent.chat().session.is_none() && listed().await.is_empty());
    let first = asked("first").await;
    agent.get_ready().await.unwrap();
    assert_eq!(asked("SEEN first").await.id, first.id);
    assert_eq!(panel.texts().last().unwrap().1, "yes");

    // 一个只用一次。
    agent.start_new();
    let second = asked("SEEN first").await;
    assert_eq!(panel.texts(), pairs(&[("SEEN first", "no")]));
    assert_ne!(second.id, first.id);

    // 准备好之后又选了别的，照新选的来。
    agent.start_new();
    agent.get_ready().await.unwrap();
    agent.choose(permissions("approve-all")).await.unwrap();
    assert_eq!(asked("third").await.permissions, "approve-all");

    // 「全部直接允许」只用于选它的那一段：为它准备的，换回缺省之后不能用。
    agent.start_new();
    agent.get_ready().await.unwrap();
    agent.start_new();
    agent.prepare(Choice::default());
    assert_eq!(asked("fourth").await.permissions, "approve-reads");

    // 思考强度也一样。
    agent.start_new();
    agent.prepare(Choice { effort: Some("high".into()), ..Choice::default() });
    agent.get_ready().await.unwrap();
    agent.prepare(Choice::default());
    assert_eq!(asked("fifth").await.effort, "");

    assert_eq!(listed().await.len(), 5);
    if let Server::Fake(fake) = &server {
        let warmed = fake.warmed();
        assert_eq!(warmed[..3], [first.id.clone(), first.id.clone(), first.id]);
        assert_eq!(warmed.len(), 6);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn pairs_over_tls_and_trusts_only_the_certificate_seen_then() {
    let server = Server::start().await;
    Panel::new(&server).connected().await;
    assert_eq!(Pairing::request("no spaces allowed", "x").await.err(), Some(AgentError::InvalidAddress));

    let pairing = Pairing::request(&server.remote_address().await, "测试设备").await.unwrap();
    let code = server.pairing_code("测试设备").await;
    let wrong = pairing.complete(PairingCode::new("0000-0000")).await;
    assert_eq!(wrong, Err(AgentError::WrongCode { attempts_left: 2 }));
    let typed = PairingCode::new(code.to_lowercase().replace('-', " "));
    let paired = pairing.complete(typed.clone()).await.unwrap();
    assert_eq!(pairing.complete(typed).await.unwrap_err().code(), Some("closed"));
    assert!(!format!("{paired:?}").contains(paired.token.as_str()));

    let remote = Panel(amai_node_core::agent::Agent::new(agent_support::quick(), Duration::from_secs(15)));
    let endpoint = |address, token| AgentEndpoint::Remote { address, token };
    remote.0.use_endpoint(Some(endpoint(paired.address.clone(), paired.token.clone())));
    remote.ask("from afar").await;
    assert_eq!(remote.texts(), pairs(&[("from afar", "echo: from afar")]));

    let other = RemoteHubAddress { fingerprint: "ab".repeat(32).parse().unwrap(), ..paired.address.clone() };
    let mismatch = AgentClient::new(endpoint(other, paired.token.clone())).settings().await;
    assert_eq!(mismatch, Err(AgentError::IdentityMismatch));

    remote.0.client().unwrap().remove_client(&paired.client).await.unwrap();
    let client = AgentClient::new(endpoint(paired.address, Token::new(paired.token.as_str())));
    assert_eq!(client.sessions(1).await.unwrap_err(), AgentError::Unauthorized);
}

#[tokio::test(flavor = "multi_thread")]
async fn deleted_conversations_are_gone_and_identifiers_cannot_point_elsewhere() {
    let server = Server::start().await;
    let panel = Panel::new(&server);
    panel.ask("hello").await;
    let client = panel.0.client().unwrap();
    let id = panel.0.chat().session.unwrap().id;
    client.delete_session(&id).await.unwrap();
    assert_eq!(client.messages(&id).await.unwrap_err().code(), Some("not_found"));
    assert_eq!(client.delete_session("../clients/x").await.unwrap_err().code(), Some("not_found"));
}
