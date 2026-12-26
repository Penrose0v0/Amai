//! 中文与日文输入法在面板里能不能用（Windows）：像用户那样打字。组字时的回车只确认文字，不发送；Esc 只放弃组字，不收起面板；
//! 候选的窗口跟着输入的位置（存成图像，要用眼睛看）。
//!
//! 换的是整个会话的输入法，检查完换回来。每按一个键之前都核对键盘还在面板里：不能打到用户的窗口里去。

use std::path::Path;

use serde_json::Value;
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance};
use windows::Win32::UI::Input::Ime::{
    IMC_SETCONVERSIONMODE, IMC_SETOPENSTATUS, IME_CMODE_FULLSHAPE, IME_CMODE_NATIVE, IME_CMODE_ROMAN,
    ImmGetDefaultIMEWnd,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{HKL, VIRTUAL_KEY, VK_ESCAPE, VK_RETURN, VK_SPACE};
use windows::Win32::UI::TextServices::{
    CLSID_TF_InputProcessorProfiles, GUID_TFCAT_TIP_KEYBOARD, ITfInputProcessorProfileMgr, TF_INPUTPROCESSORPROFILE,
    TF_IPP_FLAG_ENABLED, TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE, TF_IPPMF_FORSESSION, TF_PROFILETYPE_INPUTPROCESSOR,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GUITHREADINFO, GetGUIThreadInfo, SMTO_NORMAL, SendMessageTimeoutW, WM_IME_CONTROL,
};
use windows::core::Result;

use super::panel::{another_app, hidden, toggle};
use super::{Check, pause, system};
use crate::bridge::Page;

const CHINESE: u16 = 0x0804;
const JAPANESE: u16 = 0x0411;

pub(super) async fn ime(check: &mut Check) {
    let Some(mut other) = another_app(check).await else { return };
    // 面板后面、候选窗口周围都是检查自己的窗口，存下来的图像里没有别的。
    other.tell("cover");
    pause(300).await;
    let Ok(previous) = check.on_main(|_| active_profile()).await else {
        return check.expect("the input methods can be read", false, "");
    };

    for (language, name) in [(CHINESE, "chinese"), (JAPANESE, "japanese")] {
        let Some(profile) = check.on_main(move |_| enabled_profile(language)).await else {
            check.note("not installed here", name);
            continue;
        };
        toggle(check).await;
        check.shown(Page::Assistant).await;
        check.until_focused(Page::Assistant).await;
        let activated = check.on_main(move |_| activate(&profile)).await;
        pause(600).await;
        // 中文与日文的输入法都可能停在直接输入字母的状态。
        turn_on(language);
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
        check.expect("the input method can be chosen", activated.is_ok() && ready.is_ok(), name);
        type_with(check, language, name).await;
        toggle(check).await;
        hidden(check).await;
        // 下一种语言从新的页面开始。
        check.close(Page::Assistant).await;
    }
    let restored = check.on_main(move |_| activate(&previous)).await;
    check.expect("the previous input method is back", restored.is_ok(), "");
}

async fn type_with(check: &mut Check, language: u16, name: &str) {
    let from = check.node.events().len();
    let asked = |check: &Check| {
        check.node.events().iter().skip(from).find_map(|event| Some(event.strip_prefix("asked: ")?.to_owned()))
    };

    let typed = type_keys(check, "ni").await;
    pause(400).await;
    let composing = field(check).await;
    let typed = typed && press(check, VK_ESCAPE).await;
    pause(400).await;
    let after = field(check).await;
    let is_open = check.seen(Page::Assistant).await.is_some_and(|seen| seen.is_visible);
    let is_right = typed && !composing.is_empty() && after.is_empty() && is_open;
    check.expect("escape gives up the composition, not the panel", is_right, (name, composing, after));

    // 选词，再确认。日文的空格只是换成汉字，要再按回车才确认。
    let (letters, confirm, expected) = match language {
        CHINESE => ("nihao", &[VK_SPACE][..], "你好"),
        _ => ("nihongo", &[VK_SPACE, VK_RETURN][..], "日本語"),
    };
    let mut typed = type_keys(check, letters).await;
    pause(700).await;
    let composing = field(check).await;
    let _ = system::capture_around(check, Page::Assistant, Path::new(&format!("ime-{name}.bmp"))).await;
    for &key in confirm {
        typed &= press(check, key).await;
        pause(500).await;
    }
    let chosen = field(check).await;
    let is_right = typed && chosen == expected && asked(check).is_none();
    check.expect("choosing a candidate enters it and sends nothing", is_right, (name, composing, &chosen));

    // 中文输入法里，组字时按回车是把字母原样留下。
    let mut expected = chosen;
    if language == CHINESE {
        let typed = type_keys(check, "ceshi").await && press(check, VK_RETURN).await;
        pause(500).await;
        expected.push_str("ceshi");
        let value = field(check).await;
        let is_right = typed && value == expected && asked(check).is_none();
        check.expect("enter during a composition enters the letters and sends nothing", is_right, value);
    }

    let typed = press(check, VK_RETURN).await;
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

async fn type_keys(check: &Check, letters: &str) -> bool {
    for letter in letters.to_ascii_uppercase().bytes() {
        if !press(check, VIRTUAL_KEY(letter.into())).await {
            return false;
        }
    }
    true
}

/// 按一个键。键盘不在面板里时不按。
async fn press(check: &Check, key: VIRTUAL_KEY) -> bool {
    let is_ours = check.seen(Page::Assistant).await.is_some_and(|seen| seen.is_visible && seen.has_keyboard);
    if is_ours {
        system::press(&[key]);
        pause(80).await;
    }
    is_ours
}

// MARK: 输入法（在主线程上调用）

fn profiles() -> Result<ITfInputProcessorProfileMgr> {
    // SAFETY: 主线程已经初始化过 COM。
    unsafe { CoCreateInstance(&CLSID_TF_InputProcessorProfiles, None, CLSCTX_INPROC_SERVER) }
}

fn active_profile() -> Result<Profile> {
    let mut profile = TF_INPUTPROCESSORPROFILE::default();
    // SAFETY: `profile` 可写。
    unsafe { profiles()?.GetActiveProfile(&GUID_TFCAT_TIP_KEYBOARD, &mut profile) }?;
    Ok(Profile::of(&profile))
}

/// 这种语言的第一个可用的输入法。
fn enabled_profile(language: u16) -> Option<Profile> {
    // SAFETY: 数组可写，长度由它自己给出。
    unsafe {
        let all = profiles().ok()?.EnumProfiles(language).ok()?;
        loop {
            let (mut next, mut count) = ([TF_INPUTPROCESSORPROFILE::default()], 0);
            all.Next(&mut next, &mut count).ok()?;
            let [profile] = next;
            if count == 0 {
                return None;
            }
            if profile.dwProfileType == TF_PROFILETYPE_INPUTPROCESSOR && profile.dwFlags & TF_IPP_FLAG_ENABLED != 0 {
                return Some(Profile::of(&profile));
            }
        }
    }
}

/// 可以在线程之间传递的那几项。
struct Profile {
    kind: u32,
    language: u16,
    class: windows::core::GUID,
    id: windows::core::GUID,
    layout: isize,
}

impl Profile {
    fn of(profile: &TF_INPUTPROCESSORPROFILE) -> Self {
        Self {
            kind: profile.dwProfileType,
            language: profile.langid,
            class: profile.clsid,
            id: profile.guidProfile,
            layout: profile.hkl.0 as isize,
        }
    }
}

fn activate(profile: &Profile) -> Result<()> {
    let flags = TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE;
    let layout = HKL(profile.layout as *mut _);
    // SAFETY: 两个标识在调用期间有效。
    unsafe { profiles()?.ActivateProfile(profile.kind, profile.language, &profile.class, &profile.id, layout, flags) }
}

/// 让有键盘的窗口里的输入法开始组字。
fn turn_on(language: u16) {
    let mode = match language {
        JAPANESE => IME_CMODE_NATIVE.0 | IME_CMODE_FULLSHAPE.0 | IME_CMODE_ROMAN.0,
        _ => IME_CMODE_NATIVE.0,
    };
    let mut info = GUITHREADINFO { cbSize: size_of::<GUITHREADINFO>() as u32, ..Default::default() };
    // SAFETY: `info` 可写，大小已经填好；窗口不在时消息只是送不到。
    unsafe {
        if GetGUIThreadInfo(0, &mut info).is_err() {
            return;
        }
        let window: HWND = ImmGetDefaultIMEWnd(info.hwndFocus);
        for (command, value) in [(IMC_SETOPENSTATUS, 1), (IMC_SETCONVERSIONMODE, mode as isize)] {
            let command = WPARAM(command as usize);
            SendMessageTimeoutW(window, WM_IME_CONTROL, command, LPARAM(value), SMTO_NORMAL, 1000, None);
        }
    }
}
