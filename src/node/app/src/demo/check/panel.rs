//! 助手面板、快捷键与配对确认：什么时候出现，键盘在谁那里。

#[cfg(windows)]
use std::path::Path;
use std::time::{Duration, Instant};

use amai_node_core::config::HotKey;
use amai_node_core::instance::Os;
use serde_json::{Value, json};
use tauri::Manager;

use super::{Check, Seen, pause, system};
use crate::app::Parts;
use crate::bridge::Page;
use crate::demo::bystander::Running;
use crate::node::Node;

/// 另一个应用在前面，键盘在它那里。桌面不能用（锁着屏）时没有。
pub(super) async fn another_app(check: &mut Check) -> Option<Running> {
    if !check.on_main(|_| system::is_desktop_usable()).await {
        check.note("skipping what depends on the keyboard: the screen is locked", "");
        return None;
    }
    let mut other = Running::start().expect("this program can run again");
    check.until(|_| system::window_of(other.id())).await;
    let is_ready = give_keyboard(check, &mut other).await;
    check.expect("another app is in front", is_ready, other.seen());
    is_ready.then_some(other)
}

/// 像用户那样换到另一个应用。
async fn give_keyboard(check: &Check, other: &mut Running) -> bool {
    system::switch_to(other);
    check.until(|_| other.seen().has_keyboard).await
}

pub(super) async fn hot_key(check: &mut Check) {
    let registered = check.until(|check| check.has_event(0, "hot key registered: true")).await;
    check.expect("the hot key is registered", registered, "");

    system::press_hot_key(check).await;
    let opened = check.shown(Page::Assistant).await;
    check.expect("the hot key opens the assistant", opened.is_some(), opened);
    system::press_hot_key(check).await;
    let hidden = hidden(check).await;
    check.expect("pressing it again closes the assistant", hidden, "");

    let presets = HotKey::presets(Os::CURRENT);
    let (own, taken) = (&presets[presets.len() - 1], &presets[presets.len() - 2]);
    let mut other = Running::start().expect("this program can run again");
    other.tell(&format!("hold {}", taken.id()));
    let is_held = check.until(|_| other.seen().holds_hot_key).await;
    let from = check.node.events().len();
    check.node.set_hot_key(Some(taken.to_message(Os::CURRENT)));
    let refused = check.until(|check| check.has_event(from, "hot key registered: false")).await;
    let issues = check.node.status().borrow().node.issues.len();
    check.expect("a hot key another app holds is reported", is_held && refused && issues == 1, issues);
    drop(other);

    let from = check.node.events().len();
    check.node.set_hot_key(Some(own.to_message(Os::CURRENT)));
    let registered = check.until(|check| check.has_event(from, "hot key registered: true")).await;
    let issues = check.node.status().borrow().node.issues.len();
    check.expect("choosing a free one clears the report", registered && issues == 0, issues);

    #[cfg(target_os = "macos")]
    if system::may_press_keys() && check.on_main(|_| system::is_desktop_usable()).await {
        let keys = crate::hot_key::Combination::parse(&own.id()).expect("a preset");
        system::press_combination(keys);
        let opened = check.shown(Page::Assistant).await;
        check.expect("pressing it on the keyboard opens the assistant", opened.is_some(), own.id());
        system::press_combination(keys);
        let closed = self::hidden(check).await;
        check.expect("and closes it", closed, "");
    } else {
        check.note("skipping the real key press: locked, or this terminal may not press keys", "");
    }
}

/// 与按下快捷键相同。
pub(super) async fn toggle(check: &Check) {
    check.on_main(|app| app.state::<Parts>().panel.toggle(app)).await;
}

pub(super) async fn hidden(check: &Check) -> bool {
    let is_hidden = async || check.seen(Page::Assistant).await.is_none_or(|seen| !seen.is_visible).then_some(());
    check.within(Duration::from_secs(3), is_hidden).await.is_some()
}

pub(super) async fn panel(check: &mut Check) {
    let mut other = another_app(check).await;
    // 出现之前：核心读焦点的时候，面板还没有动静，键盘还在那个应用里。
    check.node.change_behavior(|behavior| behavior.focus_takes = Duration::from_millis(600));
    let from = check.node.events().len();
    toggle(check).await;
    pause(300).await;
    let before = check.seen(Page::Assistant).await;
    let is_reading = check.has_event(from, "panel will open") && !check.has_event(from, "panel did open");
    let is_hidden = before.as_ref().is_none_or(|seen| !seen.is_visible);
    check.expect("the focus is read before the panel appears", is_reading && is_hidden, before);
    if let Some(other) = &other {
        let seen = other.seen();
        check.expect("until then the keyboard stays in the other app", seen.has_keyboard, seen);
    }
    let shown = check.shown(Page::Assistant).await;
    let noted = check.until(|check| check.has_event(from, "panel did open")).await;
    check.expect("the panel appears", shown.is_some() && noted, &shown);
    check.node.change_behavior(|behavior| behavior.focus_takes = Duration::from_millis(30));

    if other.is_some() {
        let focused = check.until_focused(Page::Assistant).await;
        let field = "return document.hasFocus() && document.activeElement?.id";
        let field = check.script(Page::Assistant, field).await;
        check.expect("the keyboard is in the panel's text field", focused && field == Ok("question".into()), field);
    }
    let problems = check.on_main(system::problems_of_panel).await;
    check.expect("the panel floats the way it should", problems.is_empty(), problems);

    let denied = "return demo.call(`${demo.NODE}/UpdatePreferences`, [[2, true]]).then(() => 'worked', String)";
    let denied = check.script(Page::Assistant, denied).await.unwrap_or_default();
    let is_denied = denied.as_str().is_some_and(|denied| denied.contains("may not call"));
    check.expect("the panel's page cannot change settings", is_denied, denied);

    let ask = "const field = document.querySelector('#question')
        field.value = 'synthetic question'
        field.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', cancelable: true }))
        window.isSame = true";
    let _ = check.script(Page::Assistant, ask).await;
    let answering = check.until(|check| check.node.is_answering()).await;
    let _ = check.script(Page::Assistant, "document.querySelector('#close').click()").await;
    let closed = hidden(check).await && check.until(|check| check.has_event(from, "panel did close")).await;
    check.expect("the page can close the panel", closed, "");
    if let Some(other) = &other {
        let returned = check.until(|_| other.seen().has_keyboard).await;
        check.expect("closing it gives the keyboard back", returned, other.seen());
    }
    let is_answering = check.node.is_answering();
    let finished = check.until(|check| !check.node.is_answering()).await;
    toggle(check).await;
    check.shown(Page::Assistant).await;
    let answer = "return [window.isSame === true, document.querySelector('.amai').textContent.length]";
    let answer = check.script(Page::Assistant, answer).await;
    let is_kept = answering && is_answering && finished && answer == Ok(json!([true, 40]));
    check.expect("an answer goes on while the panel is hidden", is_kept, answer);

    #[cfg(target_os = "macos")]
    system::fade_panel(check).await;
    check.on_main(system::move_panel).await;
    pause(200).await;
    let moved = check.seen(Page::Assistant).await;
    toggle(check).await;
    hidden(check).await;
    toggle(check).await;
    check.shown(Page::Assistant).await;
    pause(500).await;
    let again = check.seen(Page::Assistant).await;
    let place = |seen: &Option<Seen>| seen.as_ref().map(|seen| (seen.x, seen.y, seen.width, seen.height));
    let is_moved = place(&moved) != place(&shown);
    check.expect("the panel comes back where it was", is_moved && place(&moved) == place(&again), (&moved, &again));
    system::drag_panel(check).await;

    if let Some(other) = &mut other {
        let started = Instant::now();
        system::switch_to(other);
        let left = check
            .within(Duration::from_secs(3), async || check.seen(Page::Assistant).await.filter(|seen| !seen.is_visible));
        let left = left.await.is_some();
        let after = started.elapsed().as_millis();
        check.expect("the panel closes shortly after the user leaves it", left && after >= 280, after);
        pause(300).await;
        check.expect("and leaves the keyboard where the user went", other.seen().has_keyboard, other.seen());

        toggle(check).await;
        check.shown(Page::Assistant).await;
        check.until_focused(Page::Assistant).await;
        check.parts().pages.open(&check.app, Page::Settings);
        check.shown(Page::Settings).await;
        let is_there = check.until_focused(Page::Settings).await;
        pause(1000).await;
        let stays = check.seen(Page::Assistant).await;
        let is_kept = is_there && stays.as_ref().is_some_and(|seen| seen.is_visible);
        check.expect("the panel stays while the user is in another window of the app", is_kept, stays);
        give_keyboard(check, other).await;
        let left = hidden(check).await;
        check.expect("and closes when the user goes from there to another app", left, "");
        check.close(Page::Settings).await;

        toggle(check).await;
        check.shown(Page::Assistant).await;
        check.until_focused(Page::Assistant).await;
        check.node.set_pinned(true);
        give_keyboard(check, other).await;
        pause(1000).await;
        let stays = check.seen(Page::Assistant).await;
        let is_kept = stays.as_ref().is_some_and(|seen| seen.is_visible && !seen.has_keyboard);
        check.expect("a pinned panel stays", is_kept, stays);
        toggle(check).await;
        let closed = hidden(check).await;
        check.expect("the hot key closes a pinned panel", closed && other.seen().has_keyboard, other.seen());
        check.node.set_pinned(false);
    } else {
        toggle(check).await;
        hidden(check).await;
    }

    let from = check.node.events().len();
    toggle(check).await;
    toggle(check).await;
    pause(800).await;
    let never_shown = !check.has_event(from, "panel did open") && hidden(check).await;
    check.expect("a second press while it opens cancels", never_shown, "");
}

/// 有操作等用户批准时面板自己出现；Agent 点击与输入时，应用自己的窗口让开。
pub(super) async fn approvals(check: &mut Check) {
    let shell = check.node.shell().clone();
    let mut other = another_app(check).await;

    let from = check.node.events().len();
    shell.show_panel_for_approvals();
    let shown = check.shown(Page::Assistant).await;
    pause(500).await;
    let seen = check.seen(Page::Assistant).await;
    let is_quiet = !check.has_event(from, "panel will open") && check.has_event(from, "panel did open");
    check.expect("the panel appears by itself when something waits", shown.is_some() && is_quiet, &seen);
    let has_keyboard = seen.as_ref().is_some_and(|seen| seen.has_keyboard);
    let is_with_user = other.as_ref().is_none_or(|other| other.seen().has_keyboard);
    check.expect("the keyboard stays where the user is", !has_keyboard && is_with_user, seen);
    shell.approvals_settled();
    let closed = hidden(check).await;
    check.expect("it goes away once everything is decided", closed, "");

    shell.show_panel_for_approvals();
    shell.approvals_settled();
    pause(1000).await;
    check.expect("what is decided at once does not leave a panel behind", hidden(check).await, "");

    shell.show_panel_for_approvals();
    check.shown(Page::Assistant).await;
    // 点击在鼠标移过去之后又等了这么久才按下，见平台层的 `click`。
    const SETTLES: u64 = 30;
    let takes = async || check.on_main(|app| system::takes_clicks(app, Page::Assistant)).await;
    let before = takes().await;
    let agreed = shell.set_mouse_transparent(true).await;
    pause(SETTLES).await;
    let during = takes().await;
    let restored = shell.set_mouse_transparent(false).await;
    pause(SETTLES).await;
    let after = takes().await;
    let outcome = (before, agreed, during, restored, after);
    // 锁着屏时最上面的不是任何应用的窗口。
    let is_through = outcome == (other.is_some(), true, false, true, other.is_some());
    check.expect("clicks can be made to pass through the panel", is_through, outcome);

    let Some(other) = &mut other else {
        shell.approvals_settled();
        hidden(check).await;
        return;
    };
    toggle(check).await;
    let focused = check.until_focused(Page::Assistant).await;
    check.expect("the hot key takes the keyboard to it instead of closing it", focused, "");
    give_keyboard(check, other).await;
    pause(1000).await;
    let stays = check.seen(Page::Assistant).await;
    let is_kept = stays.as_ref().is_some_and(|seen| seen.is_visible && !seen.has_keyboard);
    check.expect("while something waits it stays when the user goes elsewhere", is_kept, stays);
    shell.approvals_settled();
    pause(500).await;
    let stays = check.seen(Page::Assistant).await;
    check.expect("a panel the user has touched is theirs to close", stays.is_some_and(|seen| seen.is_visible), "");
    toggle(check).await;
    hidden(check).await;

    toggle(check).await;
    check.shown(Page::Assistant).await;
    check.until_focused(Page::Assistant).await;
    let yielded = shell.yield_keyboard().await;
    let is_with_other = other.seen().has_keyboard;
    pause(1000).await;
    let stays = check.seen(Page::Assistant).await;
    let is_kept = stays.as_ref().is_some_and(|seen| seen.is_visible && !seen.has_keyboard);
    check.expect("the keyboard can be lent to the app in front", yielded && is_with_other && is_kept, stays);
    check.expect("lending it again changes nothing", shell.yield_keyboard().await && other.seen().has_keyboard, "");
    toggle(check).await;
    hidden(check).await;

    check.parts().pages.open(&check.app, Page::Settings);
    check.shown(Page::Settings).await;
    check.until_focused(Page::Settings).await;
    let refused = !shell.yield_keyboard().await;
    check.expect("a window of the app in front keeps its keyboard", refused, "");
}

/// 开始菜单在前台时，系统不让面板拿走键盘。
#[cfg(windows)]
pub(super) async fn start_menu(check: &mut Check) {
    let Some(_other) = another_app(check).await else { return };
    // 回到右下角：别的位置可能被开始菜单盖住，点不到。
    let _ = std::fs::remove_file(check.state_directory.join("assistant-window.json"));
    let is_open = system::toggle_start_menu(check, true).await;
    pause(500).await;
    toggle(check).await;
    check.shown(Page::Assistant).await;
    pause(1000).await;
    let seen = check.seen(Page::Assistant).await;
    let stays = seen.as_ref().is_some_and(|seen| seen.is_visible);
    check.expect("the panel stays although the Start menu has the keyboard", is_open && stays, seen);
    let clicked = check.on_main(system::click_panel).await;
    let focused = check.until_focused(Page::Assistant).await;
    check.expect("a click gives it the keyboard", clicked && focused, (clicked, focused));
    toggle(check).await;
    // 到哪个应用由系统决定，通常是开始菜单打开之前的那个。
    let returned = hidden(check).await && check.until(|_| system::is_another_app_in_front()).await;
    check.expect("closing it leaves the keyboard to another app", returned, "");
    system::toggle_start_menu(check, false).await;
}

/// 材质是深色的，盖住后面的窗口。后面垫着写满黑字的白窗口：材质没有起作用时面板是白的，在白色前面它自己是中灰，
/// 页面再在上面压暗。
#[cfg(windows)]
pub(super) async fn material(check: &mut Check) {
    let Some(mut other) = another_app(check).await else { return };
    other.tell("cover");
    pause(300).await;
    toggle(check).await;
    check.shown(Page::Assistant).await;
    pause(1000).await;
    let color = system::capture_around(check, Page::Assistant, Path::new("panel.bmp")).await;
    let is_dark = color.is_some_and(|color| color.iter().all(|&part| part < 140));
    check.expect("the panel is dark in front of a white window", is_dark, color);

    let painted = check.on_main(system::paint_panel).await;
    pause(500).await;
    let color = system::capture_around(check, Page::Assistant, Path::new("painted.bmp")).await;
    // 页面声明了深色，网页视图用的是它自己的深灰。
    let is_plain = color.is_some_and(|color| color.iter().all(|&part| part < 0x40));
    check.expect("without a material it has a plain dark background", painted && is_plain, color);
}

pub(super) async fn pairing(check: &mut Check) {
    let other = another_app(check).await;
    check.node.ask_for_pairing(Some("request-1"));
    let shown = check.shown(Page::Pairing).await;
    let size = check.script(Page::Pairing, "return [innerWidth, innerHeight]").await;
    check.expect("a pairing request opens its window", shown.is_some() && size == Ok(json!([380, 270])), (shown, size));
    if let Some(other) = &other {
        pause(500).await;
        check.expect("it does not take the keyboard", other.seen().has_keyboard, other.seen());
    }
    let device = "await new Promise((resolve) => setTimeout(resolve, 200))
        return document.querySelector('#device').textContent";
    let device_name = check.script(Page::Pairing, device).await;
    check.expect("it names the device", device_name == Ok("Synthetic Laptop".into()), device_name);
    let _ = check.script(Page::Pairing, "document.querySelector('#allow').click()").await;
    let code = check.script(Page::Pairing, device).await;
    check.expect("allowing shows the code", code == Ok(Value::from("K7QM-3XPD")), code);

    let from = check.node.events().len();
    check.node.ask_for_pairing(None);
    let closed = check.until(|check| !check.exists(Page::Pairing)).await;
    let is_quiet = !check.has_event(from, "pairing dismissed: request-1");
    check.expect("it closes when the request is settled", closed && is_quiet, "");

    check.node.ask_for_pairing(Some("request-2"));
    check.shown(Page::Pairing).await;
    let from = check.node.events().len();
    check.node.ask_for_pairing(Some("request-3"));
    // 前一个窗口先销毁，新的才出现。
    pause(1000).await;
    check.shown(Page::Pairing).await;
    let request = check.script(Page::Pairing, "return new URLSearchParams(location.search).get('request')").await;
    let is_quiet = !check.has_event(from, "pairing dismissed: request-2");
    check.expect("another request gets a window of its own", request == Ok("request-3".into()) && is_quiet, request);
    check.on_main(|app| system::click_close(app, Page::Pairing)).await;
    let dismissed = check.until(|check| check.has_event(from, "pairing dismissed: request-3")).await;
    let closed = check.until(|check| !check.exists(Page::Pairing)).await;
    check.expect("closing it dismisses the request", dismissed && closed, "");
}
