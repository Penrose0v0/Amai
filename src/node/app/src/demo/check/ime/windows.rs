//! Windows 的输入法（TSF）。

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

use super::{Key, Language};
use crate::demo::check::{Check, system};

/// 输入法的一项配置，可以在线程之间传递。
#[derive(Clone)]
pub(super) struct Method {
    kind: u32,
    language: u16,
    class: windows::core::GUID,
    id: windows::core::GUID,
    layout: isize,
}

pub(super) async fn current(check: &Check) -> Option<Method> {
    check.on_main(|_| active_profile()).await.ok()
}

/// 这种语言的第一个可用的输入法。
pub(super) async fn enabled(check: &Check, language: Language) -> Option<Method> {
    let language = match language {
        Language::Chinese => 0x0804,
        Language::Japanese => 0x0411,
    };
    check.on_main(move |_| enabled_profile(language)).await
}

pub(super) async fn activate(check: &Check, method: Method) -> bool {
    check.on_main(move |_| activate_profile(&method)).await.is_ok()
}

pub(super) fn press(key: Key) {
    system::press(&[match key {
        Key::Letter(letter) => VIRTUAL_KEY(letter.to_ascii_uppercase().into()),
        Key::Return => VK_RETURN,
        Key::Space => VK_SPACE,
        Key::Escape => VK_ESCAPE,
    }]);
}

// 下面的在主线程上调用。

fn profiles() -> Result<ITfInputProcessorProfileMgr> {
    // SAFETY: 主线程已经初始化过 COM。
    unsafe { CoCreateInstance(&CLSID_TF_InputProcessorProfiles, None, CLSCTX_INPROC_SERVER) }
}

fn active_profile() -> Result<Method> {
    let mut profile = TF_INPUTPROCESSORPROFILE::default();
    // SAFETY: `profile` 可写。
    unsafe { profiles()?.GetActiveProfile(&GUID_TFCAT_TIP_KEYBOARD, &mut profile) }?;
    Ok(Method::of(&profile))
}

fn enabled_profile(language: u16) -> Option<Method> {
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
                return Some(Method::of(&profile));
            }
        }
    }
}

impl Method {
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

fn activate_profile(profile: &Method) -> Result<()> {
    let flags = TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE;
    let layout = HKL(profile.layout as *mut _);
    // SAFETY: 两个标识在调用期间有效。
    unsafe { profiles()?.ActivateProfile(profile.kind, profile.language, &profile.class, &profile.id, layout, flags) }
}

/// 让有键盘的窗口里的输入法开始组字：中文与日文的输入法都可能停在直接输入字母的状态。
pub(super) fn turn_on(language: Language) {
    let mode = match language {
        Language::Japanese => IME_CMODE_NATIVE.0 | IME_CMODE_FULLSHAPE.0 | IME_CMODE_ROMAN.0,
        Language::Chinese => IME_CMODE_NATIVE.0,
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
