//! 应用本身：菜单栏（托盘）、同一个数据目录只有一个、系统注销、内存。

use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use amai_contract::node::RecordingState;
use amai_node_core::config::Language;
use amai_node_core::node::shell::Reveal;
use tauri::Manager;
#[cfg(target_os = "macos")]
use {
    crate::app::Parts, crate::strings::Strings, crate::tray::Shown, crate::tray::model::Input,
    crate::update::UpdateState, amai_contract::node as pb, jiff::Timestamp, tauri::AppHandle,
};

use super::{Check, pause, system};
use crate::app::IN_BACKGROUND;
use crate::bridge::Page;
use crate::node::Node;

pub(super) async fn tray(check: &mut Check) {
    let place = check.on_main(|app| app.tray_by_id("amai").and_then(|tray| tray.rect().ok().flatten())).await;
    check.expect("the icon is in the menu bar or the tray", place.is_some(), place);
    #[cfg(target_os = "macos")]
    if check.on_main(|_| system::is_desktop_usable()).await {
        match system::click_icon(check).await {
            Some(opened) => check.expect("a click of the mouse on the icon opens the menu", opened, ""),
            None => check.note("skipping the click on the icon: no accessibility permission", ""),
        }
    }

    // 菜单开着的时候状态变了：开着的菜单不能消失，关掉之后换成新的。
    for (language, state) in [
        (Language::En, RecordingState::Paused),
        (Language::ZhHans, RecordingState::Running),
        (Language::Ja, RecordingState::Paused),
    ] {
        check.node.set_language(language);
        pause(300).await;
        let name = format!("menu-{}", language.tag());
        let menu = system::menu_while(check, &name, async |check: &Check| {
            check.node.change_status(|status| status.node.recording.get_or_insert_default().state = state.into());
            pause(300).await;
        });
        let stayed = menu.await;
        check.expect("an open menu survives a change", stayed, language.tag());
    }
    check.node.set_language(Language::En);
    pause(800).await;
    #[cfg(target_os = "macos")]
    menu_bar(check).await;
}

/// 系统请图标执行它的动作时，菜单要打开。随即关掉。
#[cfg(target_os = "macos")]
pub(super) async fn tray_action(check: &mut Check) {
    let is_drawn = check.within(super::LIMIT, async || check.on_main(system::icon).await.map(drop)).await.is_some();
    let rows = system::menu_rows(check).await;
    let opened = rows.as_ref().is_some_and(|rows| !rows.is_empty());
    check.expect("the action of the icon opens the menu", is_drawn && opened, (is_drawn, rows));
}

/// 每一种状态的图标与菜单里的每一行；点一项要走到它该做的事。锁着屏也能检查。
#[cfg(target_os = "macos")]
async fn menu_bar(check: &mut Check) {
    use pb::{IssueAction, IssueKind};
    const REST: &str = "— / Open Amai / Ask Amai (⌃⌥T) / — / Settings… ⌘, / — / Quit Amai ⌘Q";
    const GRANT: &str = "Open Screen Recording Settings…";

    let shows = async |check: &mut Check, name: &str, description: &str, is_template: bool, rows: &str| {
        let icon = Some((is_template, format!("Amai Test shell {description}")));
        let has_changed =
            check.within(super::LIMIT, async || (check.on_main(system::icon).await == icon).then_some(()));
        let has_changed = has_changed.await.is_some();
        let menu = system::menu_rows(check).await.map(|rows| rows.join(" / "));
        let is_right = has_changed && menu.as_deref() == Some(rows);
        check.expect(&format!("the menu bar while {name}"), is_right, (has_changed, menu));
        let picture = format!("tray-{}", name.replace(' ', "-"));
        check.on_main(move |app| system::draw_status_item(app, picture)).await;
    };

    let paused = format!("(Amai is paused) / — / Resume Recording / {REST}");
    shows(check, "paused", "is paused", true, &paused).await;
    let windows = [("Open Amai", Page::Main), ("Settings…", Page::Settings), ("Ask Amai (⌃⌥T)", Page::Assistant)];
    for (title, page) in windows {
        let chosen = system::choose(check, title).await;
        let shown = check.shown(page).await.is_some();
        check.expect("an entry of the menu opens its window", chosen && shown, (title, chosen, shown));
        check.close(page).await;
    }
    let chosen = system::choose(check, "Resume Recording").await;
    let recording = format!("(Amai is recording) / — / Pause Recording / {REST}");
    shows(check, "recording", "is recording", true, &recording).await;
    let is_asked = check.has_event(0, "set recording: true");
    check.expect("recording is resumed from the menu", chosen && is_asked, (chosen, is_asked));

    // 菜单已经收起，只有对话框能说明没有做成。
    check.node.change_behavior(|behavior| behavior.cannot_save = true);
    let chosen = system::choose(check, "Pause Recording").await;
    let explained = check.within(super::LIMIT, async || check.on_main(system::dismiss_alert).await).await;
    let expected = &Strings::of(Language::En).pause_not_saved;
    let is_right = chosen && explained.as_ref().is_some_and(|text| text.contains(expected));
    check.expect("a choice from the menu that is not saved is explained", is_right, (chosen, explained));
    check.node.change_behavior(|behavior| behavior.cannot_save = false);

    check.node.change_status(|status| {
        status.node.recording.get_or_insert_default().state = RecordingState::PermissionMissing.into();
        status.node.issues.push(pb::Issue {
            kind: IssueKind::ScreenRecordingPermission.into(),
            actions: vec![IssueAction::GrantScreenRecording.into(), IssueAction::Relaunch.into()],
            ..Default::default()
        });
    });
    let needs_permission = format!(
        "(Amai is waiting for screen recording permission) / — / \
         (⚠︎ Screen recording permission is required to record. After allowing it in) / \
         (\u{2003} System Settings, restart Amai for it to take effect) / {GRANT} / Restart Amai / — / \
         Pause Recording / {REST}"
    );
    let waiting = "is waiting for screen recording permission";
    shows(check, "permission missing", waiting, true, &needs_permission).await;
    let chosen = system::choose(check, GRANT).await;
    let asked = check.until(|check| check.has_event(0, "request permission")).await;
    check.expect("what to do about a problem is one click away", chosen && asked, (chosen, asked));

    check.node.change_status(|status| {
        status.node.issues.clear();
        status.node.onboarding_required = true;
    });
    let onboarding = "(Amai hasn't started recording) / — / Continue Setup… / — / Quit Amai ⌘Q";
    shows(check, "onboarding", waiting, true, onboarding).await;
    let chosen = system::choose(check, "Continue Setup…").await;
    let shown = check.shown(Page::Onboarding).await.is_some();
    check.expect("setup is continued from the menu", chosen && shown, (chosen, shown));
    check.node.change_status(|status| {
        status.node.recording.get_or_insert_default().state = RecordingState::Paused.into();
        status.node.onboarding_required = false;
    });
    check.close(Page::Onboarding).await;
    shows(check, "paused again", "is paused", true, &paused).await;

    // 演示查不到新版本，直接给出。上一次看的菜单可能还没有完全收起，那时换不了。
    let show = |app: &AppHandle| {
        let parts = app.state::<Parts>();
        let status = parts.node.status().borrow().clone();
        let update = UpdateState { available: Some("0.6.0".into()), ..Default::default() };
        let input = Input { status: &status, update: &update, hot_key: Some("⌃⌥T"), now: Timestamp::now() };
        let content = parts.tray.changed(&input, Strings::of(Language::En))?;
        matches!(parts.tray.show(app, &parts.commands, content), Ok(Shown::Done)).then_some(())
    };
    check.within(super::LIMIT, async || check.on_main(show).await).await;
    let update = format!("Update to v0.6.0 / — / {paused}");
    shows(check, "an update is available", "is paused", false, &update).await;
}

/// 升级与卸载时安装程序请应用退出，那时菜单可能还开着。
#[cfg(windows)]
pub(super) async fn quit_with_an_open_menu(check: &mut Check) {
    let program = std::env::current_exe().expect("this program has a path");
    // 另一份应用，用自己的数据目录：这一份还要接着检查。
    let state_directory = check.state_directory.join("another");
    let copy = Command::new(&program).args([IN_BACKGROUND, "--state"]).arg(&state_directory).spawn();
    let mut copy = copy.expect("this program can run again");
    let process = copy.id();
    let opened = check.within(super::LIMIT, async || system::open_menu_of(process).then_some(())).await.is_some();
    let started = Instant::now();
    let has_quit = tokio::task::spawn_blocking(move || crate::quit_running(&state_directory));
    let has_quit = tokio::time::timeout(super::LIMIT, has_quit).await.is_ok_and(|quit| quit.is_ok_and(|quit| quit));
    let took = started.elapsed().as_millis();
    let _ = copy.kill();
    let _ = copy.wait();
    check.expect("the app quits while its menu is open", opened && has_quit, (opened, took));
}

/// 系统的选文件夹的对话框，与在资源管理器里显示。只取消，不选：macOS 只让用户自己按「打开」，Windows 会记住选过的位置。
pub(super) async fn folders(check: &mut Check) {
    let shell = check.node.shell().clone();
    check.parts().pages.open(&check.app, Page::Settings);
    check.shown(Page::Settings).await;
    let is_in_use = check.until_focused(Page::Settings).await;
    let choice = tokio::spawn(shell.choose_folder());
    let belongs = check.within(super::LIMIT, async || check.on_main(system::cancel_dialog_of_settings).await).await;
    let choice = tokio::time::timeout(super::LIMIT, choice).await;
    // macOS 锁着屏的时候没有哪个窗口在用，对话框是单独的。
    let is_right = if is_in_use || cfg!(windows) { belongs == Some(true) } else { belongs.is_some() };
    check.expect("a folder is chosen in a dialog of the window in use", is_right, (is_in_use, belongs));
    check.expect("cancelling it chooses nothing", matches!(choice, Ok(Ok(None))), "");

    let folder = check.state_directory.join("Synthetic folder 合成 フォルダ");
    std::fs::create_dir_all(&folder).expect("a writable directory");
    #[cfg(windows)]
    {
        let file = folder.join("synthetic.md");
        std::fs::write(&file, "synthetic").expect("a writable directory");
        for (what, reveal) in [("a folder", Reveal::Folder(&folder)), ("a file in its folder", Reveal::Item(&file))] {
            let already_open = system::explorer_windows();
            let asked = shell.reveal(reveal);
            let shown = check.until(|_| system::close_explorer("Synthetic folder", &already_open)).await;
            check.expect("Explorer shows it", asked.is_ok() && shown, what);
        }
    }
    // 访达的窗口没有授权就关不掉，不替用户打开。
    #[cfg(target_os = "macos")]
    check.note("not checked here: choosing one, and showing it in the Finder", "");
    let missing = [Reveal::Folder(&folder.join("missing")), Reveal::Item(&folder.join("missing.md"))];
    let is_error = missing.map(|missing| shell.reveal(missing).is_err());
    check.expect("showing what is gone is an error", is_error == [true, true], is_error);
}

pub(super) async fn single_instance(check: &mut Check) {
    let state_directory = check.state_directory.clone();
    let start = |arguments: &[&str]| {
        let program = std::env::current_exe().expect("this program has a path");
        let started = Instant::now();
        let status =
            Command::new(program).arg("--state").arg(&state_directory).args(arguments).stderr(Stdio::null()).status();
        (status.is_ok_and(|status| status.success()), started.elapsed().as_millis())
    };
    let quiet = start(&[IN_BACKGROUND]);
    pause(1000).await;
    let is_quiet = quiet.0 && !check.exists(Page::Main);
    check.expect("a second copy started at login leaves at once", is_quiet, quiet);

    let left = start(&[]);
    let shown = check.shown(Page::Main).await.is_some();
    check.expect("a second copy brings up the first one's window", left.0 && shown, left);
}

/// 终端或者系统的工具要求结束：先收尾；再催一次就立即结束。
#[cfg(target_os = "macos")]
pub(super) async fn signals(check: &mut Check) {
    use std::cell::RefCell;
    use std::io::{BufRead, BufReader};
    use std::sync::{Arc, Mutex};

    use rustix::process::{Pid, Signal, kill_process};

    let program = std::env::current_exe().expect("this program has a path");
    for (what, signal, options, is_impatient) in [
        ("SIGTERM winds the app down", Signal::TERM, &["--stop-takes", "0.5"][..], false),
        ("SIGINT winds the app down", Signal::INT, &["--stop-takes", "0.5"], false),
        ("an open menu does not hold it up", Signal::TERM, &["--stop-takes", "0.5", "--open-menu"], false),
        ("a second signal does not wait", Signal::TERM, &["--stop-takes", "60"], true),
    ] {
        // 另一份应用，用自己的数据目录：这一份还要接着检查。
        let mut copy = Command::new(&program)
            .arg(IN_BACKGROUND)
            .args(options)
            .arg("--state")
            .arg(check.state_directory.join("another"))
            .stderr(Stdio::piped())
            .spawn()
            .expect("this program can run again");
        let process = Pid::from_child(&copy);
        let log = Arc::new(Mutex::new(Vec::new()));
        let lines = BufReader::new(copy.stderr.take().expect("piped")).lines();
        let seen = log.clone();
        std::thread::spawn(move || lines.map_while(Result::ok).for_each(|line| seen.lock().unwrap().push(line)));
        let copy = RefCell::new(copy);
        let logged = async |line: &str| check.until(|_| log.lock().unwrap().iter().any(|logged| logged == line)).await;

        let started =
            logged("node: started").await && (!options.contains(&"--open-menu") || logged("menu: open").await);
        let asked = Instant::now();
        let _ = kill_process(process, signal);
        let stopping = logged("node: stopping").await;
        if is_impatient {
            let _ = kill_process(process, signal);
        }
        let ended = check.within(Duration::from_secs(5), async || copy.borrow_mut().try_wait().ok().flatten()).await;
        let took = asked.elapsed().as_millis();
        if ended.is_none() {
            let _ = copy.borrow_mut().kill();
        }
        // 立即结束的没有正常的退出码。
        let is_right = ended.is_some_and(|status| status.success() != is_impatient);
        let has = |line: &str| log.lock().unwrap().iter().any(|logged| logged == line);
        // 不等收尾的，至少要请 Hub 退出。
        let is_wound_down =
            has("node: stopped") != is_impatient && has("node: the hub was asked to quit") == is_impatient;
        check.expect(what, started && stopping && is_right && is_wound_down, (ended, took));
    }
}

/// 各个状态下全部进程占用的内存。每一步等几秒，让系统把不用的收回去。
pub(super) async fn memory(check: &mut Check) {
    let measure = async |check: &Check, what: &str| {
        let processes = check.on_main(system::processes).await;
        let total: f64 = processes.iter().map(|(_, megabytes)| megabytes).sum();
        println!("      {what:<44} {total:>6.1} MB  {processes:?}");
    };
    pause(3000).await;
    measure(check, "no window").await;
    for round in 1..=2 {
        check.node.show_main();
        check.shown(Page::Main).await;
        pause(5000).await;
        measure(check, &format!("the main window is open ({round})")).await;
        check.close(Page::Main).await;
        pause(10_000).await;
        measure(check, &format!("10 s after it closed ({round})")).await;
    }
    check.on_main(|app| app.state::<crate::app::Parts>().panel.toggle(app)).await;
    check.shown(Page::Assistant).await;
    pause(3000).await;
    measure(check, "the assistant is open").await;
    check.parts().panel.close(&check.app);
    pause(5000).await;
    measure(check, "5 s after it closed, its page is kept").await;
    let kept = check.exists(Page::Assistant);
    let started = Instant::now();
    let gone = check.within(Duration::from_secs(200), async || (!check.exists(Page::Assistant)).then_some(())).await;
    let after = started.elapsed().as_secs() + 5;
    check.expect("a hidden assistant is let go after three minutes", kept && gone.is_some() && after >= 175, after);
    pause(10_000).await;
    measure(check, "10 s after that").await;
}

#[cfg(windows)]
pub(super) async fn session(check: &mut Check) {
    let from = check.node.events().len();
    let started = Instant::now();
    let answered = system::end_session(&check.state_directory);
    let took = started.elapsed().as_millis();
    let stopped = check.has_event(from, "stopped");
    check.expect("the node stops before the session ends", answered && stopped, took);
}
