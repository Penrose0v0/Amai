use std::sync::atomic::Ordering;

use super::*;
use crate::agent::testing::FakeAgent;
use crate::node::assistant::testing::{Fixture, until};
use crate::node::assistant::{PanelOptions, Question};
use crate::node::screen_context::testing::copied;
use crate::perception::live::LiveContextError;
use pb::watch_conversation_response::Update;

impl Fixture {
    async fn ask(&self, question: &str) {
        assert_eq!(self.assistant.ask(question.into()).await, Asked::Started, "{question}");
        self.idle().await;
    }

    fn texts(&self) -> Vec<(String, String)> {
        let exchanges = self.assistant.shown().exchanges;
        exchanges.iter().map(|exchange| (exchange.question.clone(), exchange.answer.clone())).collect()
    }

    fn session(&self) -> String {
        self.assistant.shown_session().unwrap()
    }

    fn attaches_screen(&self) {
        self.assistant.set_options(PanelOptions { pinned: false, attach_screen: true });
    }

    /// 旧助手留下的一段：一问一答。
    fn archives(&self, id: &str, question: &str, at: &str) {
        let message = |role: &str, text: &str| hub::AssistantMessage {
            role: role.into(),
            text: text.into(),
            create_time: Some(timestamp(at.parse().unwrap())).into(),
            ..Default::default()
        };
        let messages = vec![message("user", question), message("assistant", "an old answer")];
        self.archive.transcripts.lock().unwrap().insert(id.into(), messages);
    }
}

fn code(result: Result<(), pb::AgentProblem>) -> String {
    result.unwrap_err().code
}

#[tokio::test]
async fn a_question_takes_along_what_is_on_the_screen() {
    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    *fixture.archive.name.lock().unwrap() = Some("Desk Mac".into());
    fixture.ask("hello").await;
    let received = agent.received(&fixture.session());
    assert!(received.contains("finish the sync") && received.contains("Desk Mac"), "{received}");
    assert!(!received.contains("screenshot"), "{received}");

    // Hub 一时说不出名称：用上次的。
    *fixture.archive.name.lock().unwrap() = None;
    fixture.attaches_screen();
    fixture.assistant.start_new();
    fixture.ask("LOOK").await;
    assert!(fixture.texts()[0].1.starts_with("sees image/jpeg of "));
    let received = agent.received(&fixture.session());
    assert!(received.contains("Desk Mac"), "{received}");
    assert!(received.contains("Attached: a screenshot of the front window, with secrets painted over."), "{received}");

    *fixture.live.screen.lock().unwrap() = Err(LiveContextError::Blocked("a private window".into()));
    *fixture.live.text.lock().unwrap() = Err(LiveContextError::Blocked("a private window".into()));
    fixture.assistant.start_new();
    fixture.ask("LOOK").await;
    assert_eq!(fixture.texts()[0].1, "sees ");
    let received = agent.received(&fixture.session());
    assert!(received.contains("The user asked to attach a screenshot, but there is none: "), "{received}");
    let blocked = |panel: &pb::PanelState| panel.focus.as_option().unwrap().screen_blocked;
    assert!(blocked(&fixture.assistant.watch_panel().borrow()));
}

#[tokio::test]
async fn secrets_are_taken_out_of_a_question_unless_the_user_says_otherwise() {
    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    assert_eq!(fixture.assistant.ask("password: hunter2".into()).await, Asked::Withheld);
    assert!(fixture.texts().is_empty());
    fixture.ask("why does this fail?\npassword: hunter2").await;
    let question = fixture.texts()[0].0.clone();
    assert!(question.starts_with("why does this fail?\n") && !question.contains("hunter2"), "{question}");
    assert!(!agent.received(&fixture.session()).contains("hunter2"));

    fixture.screens_input.store(false, Ordering::SeqCst);
    fixture.ask("  password: hunter2 ").await;
    assert_eq!(fixture.texts()[1].0, "password: hunter2");
}

#[tokio::test]
async fn files_are_handed_over_in_pieces_and_kept_when_the_question_changes() {
    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    let prepare = |id: &str, data: &[u8]| fixture.assistant.prepare_file(id, "notes.txt", data, false);
    let files = || fixture.assistant.shown().exchanges.last().unwrap().files.clone();
    prepare("a", b"one ").unwrap();
    prepare("a", b"two").unwrap();
    prepare("left out", b"x").unwrap();
    let question = |text: &str, files: &[&str], replaces_last| Question {
        text: text.into(),
        files: files.iter().map(|id| (*id).to_owned()).collect(),
        replaces_last,
    };
    assert_eq!(fixture.assistant.ask(question("read it", &["a"], false)).await, Asked::Started);
    fixture.idle().await;
    let sent = files();
    assert_eq!((sent.len(), sent[0].name.as_str(), sent[0].size), (1, "notes.txt", 7));
    // 没有用上的不留到下一次。
    let Asked::Failed(problem) = fixture.assistant.ask(question("again", &["left out"], false)).await else {
        panic!("it is gone")
    };
    assert_eq!(problem.code, "no_file");

    assert_eq!(fixture.assistant.regenerate().await, Asked::Started);
    fixture.idle().await;
    assert_eq!(files(), sent);
    prepare("b", b"more").unwrap();
    assert_eq!(fixture.assistant.ask(question("read both", &[&sent[0].id, "b"], true)).await, Asked::Started);
    fixture.idle().await;
    assert_eq!((fixture.texts().len(), files().len(), files()[0].id.clone()), (1, 2, sent[0].id.clone()));

    let large = vec![0; MAX_FILE];
    prepare("large", &large).unwrap();
    assert_eq!(code(prepare("large", b"x")), "too_large");
    prepare("one", &large).unwrap();
    prepare("two", &large).unwrap();
    assert_eq!(code(prepare("three", b"x")), "too_large");
    fixture.assistant.prepare_file("three", "notes.txt", b"x", true).unwrap();
    prepare("one", &large).unwrap();
}

/// 经复制读到的选区只用一次；重新生成时沿用上次带上的全部；没有送到时留给下一次。
#[tokio::test]
async fn a_copied_selection_is_used_once() {
    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    until("connected", || fixture.chosen.agent().is_connected()).await;
    *fixture.live.opening.lock().unwrap() = copied("Slack", "the copied words");
    fixture.assistant.will_open().await;

    agent.configure(|settings| settings["backends"][0]["login"] = "none".into());
    fixture.chosen.agent().refresh_settings().await.unwrap();
    let Asked::Failed(problem) = fixture.assistant.ask("SEEN the copied words".into()).await else {
        panic!("no login")
    };
    assert_eq!(problem.code, "login_required");
    agent.configure(|settings| settings["backends"][0]["login"] = "own".into());
    fixture.chosen.agent().refresh_settings().await.unwrap();

    // 正在重新连接，用户等不及撤回了。
    agent.stop();
    until("disconnected", || !fixture.chosen.agent().is_connected()).await;
    let asking = tokio::spawn({
        let assistant = fixture.assistant.clone();
        async move { assistant.ask("SEEN the copied words".into()).await }
    });
    until("the question", || fixture.assistant.is_answering()).await;
    fixture.assistant.stop_answering().await.unwrap();
    assert_eq!(asking.await.unwrap(), Asked::Canceled);
    agent.restart().await;
    assert!(fixture.assistant.handed_over.lock().unwrap().is_some());

    fixture.assistant.start_new();
    fixture.assistant.will_open().await;
    fixture.ask("SEEN the copied words").await;
    assert_eq!(fixture.texts().last().unwrap().1, "yes");
    let count = || agent.received(&fixture.session()).matches("Selected").count();
    let once = count();
    assert!(once >= 1);

    assert_eq!(fixture.assistant.regenerate().await, Asked::Started);
    fixture.idle().await;
    assert_eq!((fixture.texts().len(), count()), (1, once * 2));
    fixture.ask("next").await;
    assert_eq!(count(), once * 2);
}

#[tokio::test]
async fn questions_that_cannot_be_asked_say_why() {
    let none = Fixture::new(None);
    let Asked::Failed(problem) = none.assistant.ask("hello".into()).await else { panic!("there is no agent") };
    assert_eq!(problem.kind.as_known(), Some(pb::AgentProblemKind::Unreachable));

    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    let Asked::Failed(problem) = fixture.assistant.regenerate().await else { panic!("nothing was asked") };
    assert_eq!(problem.code, "not_found");
    assert_eq!(fixture.assistant.ask("SLEEP".into()).await, Asked::Started);
    // 正在回答时可以接着说，不能换掉问题。
    assert_eq!(fixture.assistant.ask("another".into()).await, Asked::Started);
    let replacing = Question { replaces_last: true, ..Question::from("another") };
    let Asked::Failed(problem) = fixture.assistant.ask(replacing).await else { panic!("it is busy") };
    assert_eq!(problem.code, "busy");
    fixture.assistant.stop_answering().await.unwrap();
    fixture.idle().await;
    assert_eq!(fixture.assistant.shown().exchanges[0].status, ExchangeStatus::Interrupted);
}

#[tokio::test]
async fn a_new_conversation_starts_after_the_panel_was_closed_for_a_while() {
    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    let reopen = async |away: SignedDuration| {
        fixture.assistant.did_close();
        fixture.clock.advance(away.unsigned_abs());
        fixture.assistant.will_open().await;
        fixture.assistant.did_open();
        fixture.texts().len()
    };
    fixture.ask("first").await;
    assert_eq!(reopen(SignedDuration::from_secs(179)).await, 1);
    assert_eq!(reopen(SignedDuration::from_secs(180)).await, 0);

    // 关上时还在执行：用户是回来看结果的。
    assert_eq!(fixture.assistant.ask("SLEEP".into()).await, Asked::Started);
    assert_eq!(reopen(SignedDuration::from_hours(1)).await, 1);
    fixture.assistant.did_close();
    fixture.assistant.stop_answering().await.unwrap();
    fixture.idle().await;
    fixture.clock.advance(Duration::from_secs(3600));
    fixture.assistant.will_open().await;
    assert_eq!(fixture.texts().len(), 1);
    assert_eq!(reopen(SignedDuration::from_mins(3)).await, 0);
}

#[tokio::test]
async fn the_agent_starts_as_the_panel_opens() {
    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    fixture.assistant.will_open().await;
    until("the first time", || agent.warmed().len() == 1).await;
    fixture.assistant.did_open();
    assert!(fixture.assistant.conversations("").await.is_empty());
    // 看了一眼就关上，又打开。
    fixture.assistant.did_close();
    fixture.assistant.will_open().await;
    until("the second time", || agent.warmed().len() == 2).await;
    fixture.ask("first").await;
    assert_eq!(agent.warmed(), [fixture.session(), fixture.session()]);

    // 正在回答时它已经在运行；不能提问时也不启动。
    assert_eq!(fixture.assistant.ask("SLEEP".into()).await, Asked::Started);
    fixture.assistant.will_open().await;
    fixture.assistant.stop_answering().await.unwrap();
    fixture.idle().await;
    agent.configure(|settings| settings["backends"][0]["login"] = "none".into());
    fixture.chosen.agent().refresh_settings().await.unwrap();
    fixture.assistant.will_open().await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(agent.warmed().len(), 2);
}

#[tokio::test]
async fn both_histories_are_listed_together_and_can_be_opened_and_deleted() {
    let agent = FakeAgent::start().await;
    agent.add_session("s-old", "from yesterday", "api", "2026-12-26T10:00:00Z");
    agent.add_session("s-job", "a scheduled task", "job:daily", "2026-12-27T10:00:00Z");
    agent.add_session("s-terminal", "in a terminal", "cli", "2026-12-24T10:00:00Z");
    agent.add_session("s-empty", "", "api", "2026-12-27T10:00:00Z");
    let fixture = Fixture::new(Some(&agent));
    fixture.archives("h-1", "an old question", "2026-12-25T10:00:00Z");
    let list = async || {
        let conversations = fixture.assistant.conversations("").await;
        conversations.into_iter().map(|one| (one.id, one.archived, one.running)).collect::<Vec<_>>()
    };
    let row = |id: &str, archived| (id.to_owned(), archived, false);
    until("connected", || fixture.chosen.agent().is_connected()).await;
    assert_eq!(list().await, [row("s-old", false), row("h-1", true), row("s-terminal", false)]);

    let found = async |query: &str| {
        let found = fixture.assistant.conversations(query).await;
        found.into_iter().map(|one| (one.id, one.title)).collect::<Vec<_>>()
    };
    assert_eq!(found("AN Question").await, [("h-1".into(), "an old question".into())]);
    fixture.assistant.rename("s-old", "renamed").await.unwrap();
    assert_eq!(found("renamed").await, [("s-old".into(), "renamed".into())]);
    assert_eq!(code(fixture.assistant.rename("s-gone", "x").await), "not_found");

    fixture.assistant.open("h-1", true).await.unwrap();
    assert_eq!(fixture.texts(), [("an old question".into(), "an old answer".into())]);
    let shown = fixture.assistant.shown().head;
    assert!(shown.archived && !shown.loading && shown.id == "h-1");
    let Asked::Failed(problem) = fixture.assistant.ask("more".into()).await else { panic!("it is read only") };
    assert_eq!((problem.code.as_str(), fixture.assistant.shown_session()), ("read_only", None));
    fixture.assistant.stop_answering().await.unwrap();

    fixture.assistant.open("s-old", false).await.unwrap();
    fixture.ask("back again").await;
    assert_eq!(fixture.session(), "s-old");
    assert_eq!(code(fixture.assistant.open("s-gone", false).await), "not_found");
    assert_eq!(fixture.session(), "s-old");

    assert_eq!(fixture.assistant.ask("SLEEP".into()).await, Asked::Started);
    assert_eq!(code(fixture.assistant.delete("s-old", false).await), "busy");
    assert!(list().await.contains(&("s-old".into(), false, true)));
    // 正在执行的留下；在终端里开始的不动。
    fixture.assistant.start_new();
    assert_eq!(fixture.assistant.delete_all().await, (1, None));
    assert_eq!(list().await, [("s-old".to_owned(), false, true), row("s-terminal", false)]);

    fixture.archives("h-2", "another", "2026-12-20T10:00:00Z");
    fixture.assistant.open("h-2", true).await.unwrap();
    fixture.assistant.delete("h-2", true).await.unwrap();
    assert!(fixture.assistant.shown() == Shown { head: fixture.assistant.shown().head, exchanges: Vec::new() });
    assert!(!fixture.assistant.shown().head.archived);

    // 一边连不上时照样列出另一边，删除时说明还有没删的。
    fixture.archive.is_gone.store(true, Ordering::SeqCst);
    assert_eq!(list().await.len(), 2);
    let (_, problem) = fixture.assistant.delete_all().await;
    assert_eq!(problem.unwrap().kind.as_known(), Some(pb::AgentProblemKind::HubUnreachable));
}

#[tokio::test]
async fn only_what_changed_is_sent_again() {
    let agent = FakeAgent::start().await;
    let fixture = Fixture::new(Some(&agent));
    let mut next = fixture.assistant.conversation_updates();
    let mut next = move || next().map(|response| response.update.unwrap());
    let Some(Update::Conversation(first)) = next() else { panic!("the whole comes first") };
    assert!(first.exchanges.is_empty() && !first.withheld_line.is_empty());
    assert_eq!(next(), None);

    fixture.ask("one").await;
    let Some(Update::Conversation(whole)) = next() else { panic!("a new exchange") };
    assert_eq!((whole.exchanges.len(), whole.busy), (1, false));
    assert_eq!(whole.exchanges[0].answer, "echo: one");

    assert_eq!(fixture.assistant.ask("RUN make".into()).await, Asked::Started);
    until("a question", || !fixture.chosen.agent().questions().is_empty()).await;
    let Some(Update::Conversation(whole)) = next() else { panic!("a new exchange") };
    let running = &whole.exchanges[1];
    assert!(whole.busy && running.status.as_known() == Some(pb::ExchangeStatus::Running));
    assert_eq!((running.tools[0].title.as_str(), running.tools[0].name.as_str()), ("make", "Bash"));

    // 只有一问一答变了：流式的文字走这里。
    let mut last = fixture.assistant.shown();
    let shown = last.clone();
    let mut exchange = (*last.exchanges[1]).clone();
    exchange.answer = "half".into();
    last.exchanges[1] = Arc::new(exchange);
    let Some(Update::Exchange(only)) = difference(&last, &shown) else { panic!("one exchange") };
    assert_eq!((only.id.as_str(), only.answer.as_str()), (running.id.as_str(), ""));
    fixture.assistant.stop_answering().await.unwrap();
    fixture.idle().await;
    fixture.assistant.start_new();
    let Some(Update::Conversation(new)) = next() else { panic!("another conversation") };
    assert!(new.exchanges.is_empty() && new.id.is_empty());
}

#[test]
fn memories_that_were_read_can_be_opened() {
    let source = |category: &str, date: Option<&str>| {
        let source = MemorySource { category: category.into(), section: None, date: date.map(str::to_owned) };
        source_message(&source).map(|source| source.file)
    };
    assert_eq!(source("daily", Some("2026-12-26")).as_deref(), Some("daily/2026-12-26.md"));
    assert_eq!(source("work", None).as_deref(), Some("work.md"));
    assert_eq!(source("../secrets", None), None);
}

#[test]
fn old_transcripts_become_questions_with_answers() {
    let message =
        |role: &str, text: &str| hub::AssistantMessage { role: role.into(), text: text.into(), ..Default::default() };
    let messages = [
        message("assistant", "a greeting"),
        message("user", "one"),
        message("user", "two"),
        message("assistant", "answer two"),
        message("assistant", "and more"),
    ];
    let texts: Vec<_> = archived_exchanges(&messages)
        .iter()
        .map(|exchange| (exchange.question.clone(), exchange.answer.clone()))
        .collect();
    let expected = [("", "a greeting"), ("one", ""), ("two", "answer two"), ("", "and more")];
    assert_eq!(texts, expected.map(|(question, answer)| (question.to_owned(), answer.to_owned())));
}
