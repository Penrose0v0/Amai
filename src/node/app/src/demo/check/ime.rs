//! 中文与日文输入法在面板里能不能用：像用户那样打字。组字时的回车只确认文字，不发送；Esc 只放弃组字，不收起面板；
//! 候选的窗口跟着输入的位置（存成图像，要用眼睛看）。
//!
//! 换的是整个会话的输入法，检查完换回来。每按一个键之前都核对键盘还在面板里：不能打到用户的窗口里去。

#[cfg(target_os = "macos")]
#[path = "ime/macos.rs"]
mod method;
#[cfg(windows)]
#[path = "ime/windows.rs"]
mod method;

use std::path::Path;

use serde_json::Value;

use super::panel::{another_app, hidden, toggle};
use super::{Check, pause, system};
use crate::bridge::Page;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Language {
    Chinese,
    Japanese,
}

#[derive(Clone, Copy)]
enum Key {
    Letter(u8),
    Return,
    Space,
    Escape,
}

pub(super) async fn ime(check: &mut Check) {
    if !system::may_press_keys() {
        return check.note("skipping: this terminal may not press keys (Accessibility)", "");
    }
    let Some(mut other) = another_app(check).await else { return };
    // 面板后面、候选窗口周围都是检查自己的窗口，存下来的图像里没有别的。
    other.tell("cover");
    pause(300).await;
    let Some(previous) = method::current(check).await else {
        return check.expect("the input methods can be read", false, "");
    };

    for (language, name) in [(Language::Chinese, "chinese"), (Language::Japanese, "japanese")] {
        let Some(chosen) = method::enabled(check, language).await else {
            check.note("not installed here", name);
            continue;
        };
        toggle(check).await;
        check.shown(Page::Assistant).await;
        check.until_focused(Page::Assistant).await;
        let activated = method::activate(check, chosen).await;
        pause(600).await;
        method::turn_on(language);
        pause(300).await;
        let record = "const field = document.querySelector('#question')
            field.value = ''
            window.keys = []
            for (const type of ['compositionstart', 'compositionend', 'keydown']) {
              field.addEventListener(type, (event) => {
                keys.push([type, event.data ?? event.key, event.isComposing ?? null, event.keyCode ?? null])
              })
            }";
        let ready = check.script(Page::Assistant, record).await;
        check.expect("the input method can be chosen", activated && ready.is_ok(), name);
        type_with(check, language, name).await;
        toggle(check).await;
        hidden(check).await;
        // 下一种语言从新的页面开始。
        check.close(Page::Assistant).await;
    }
    let restored = method::activate(check, previous).await;
    check.expect("the previous input method is back", restored, "");
}

async fn type_with(check: &mut Check, language: Language, name: &str) {
    let from = check.node.events().len();
    let asked = |check: &Check| {
        check.node.events().iter().skip(from).find_map(|event| Some(event.strip_prefix("asked: ")?.to_owned()))
    };

    let typed = type_keys(check, "ni").await;
    pause(400).await;
    let composing = field(check).await;
    // 有的输入法先退回到没有转换的样子，再按一次才放弃。
    let (mut typed, mut after) = (typed, composing.clone());
    for _ in 0..3 {
        if !after.is_empty() {
            typed &= press(check, Key::Escape).await;
            pause(400).await;
            after = field(check).await;
        }
    }
    let is_open = check.seen(Page::Assistant).await.is_some_and(|seen| seen.is_visible);
    let is_right = typed && !composing.is_empty() && after.is_empty() && is_open;
    check.expect("escape gives up the composition, not the panel", is_right, (name, composing, after));

    // 选词，再确认。日文的空格只是换一个候选，换到哪一个看用过哪些词；要再按回车才确认，候选列表开着时先收起它，又多一次。
    let (letters, expected) = match language {
        Language::Chinese => ("nihao", "你好"),
        Language::Japanese => ("nihongo", "日本"),
    };
    let mut typed = type_keys(check, letters).await;
    pause(700).await;
    let composing = field(check).await;
    let _ = system::capture_around(check, Page::Assistant, Path::new(&format!("ime-{name}.{}", system::PICTURE))).await;
    typed &= press(check, Key::Space).await;
    pause(500).await;
    for _ in 0..3 {
        if is_composing(check).await {
            typed &= press(check, Key::Return).await;
            pause(500).await;
        }
    }
    let chosen = field(check).await;
    let is_right = typed && !is_composing(check).await && chosen.starts_with(expected) && asked(check).is_none();
    check.expect("choosing a candidate enters it and sends nothing", is_right, (name, composing, &chosen));

    // 中文输入法里，组字时按回车是把字母原样留下。
    let mut expected = chosen;
    if language == Language::Chinese {
        let typed = type_keys(check, "ceshi").await && press(check, Key::Return).await;
        pause(500).await;
        expected.push_str("ceshi");
        let value = field(check).await;
        let is_right = typed && value == expected && asked(check).is_none();
        check.expect("enter during a composition enters the letters and sends nothing", is_right, value);
    }

    let typed = press(check, Key::Return).await;
    let sent = check.until(|check| asked(check).is_some()).await;
    let question = asked(check);
    check.expect("the next enter sends", typed && sent && question.as_ref() == Some(&expected), question);
    let keys = check.script(Page::Assistant, "return keys").await;
    check.note("what the page saw", keys.map(|keys| keys.to_string()));
}

/// 输入框里现在的文字，包括还在组字的。
async fn field(check: &Check) -> String {
    match check.script(Page::Assistant, "return document.querySelector('#question').value").await {
        Ok(Value::String(text)) => text,
        _ => String::new(),
    }
}

async fn is_composing(check: &Check) -> bool {
    let last = "return keys.findLast(([type]) => type.startsWith('composition'))?.[0] === 'compositionstart'";
    check.script(Page::Assistant, last).await == Ok(Value::Bool(true))
}

async fn type_keys(check: &Check, letters: &str) -> bool {
    for letter in letters.bytes() {
        if !press(check, Key::Letter(letter)).await {
            return false;
        }
    }
    true
}

/// 按一个键。键盘不在面板里时不按。
async fn press(check: &Check, key: Key) -> bool {
    let is_ours = check.seen(Page::Assistant).await.is_some_and(|seen| seen.is_visible && seen.has_keyboard);
    if is_ours {
        method::press(key);
        pause(80).await;
    }
    is_ours
}
