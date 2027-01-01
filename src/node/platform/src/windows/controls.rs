//! 标准控件：从窗口的类与样式就能知道的事，以及标准消息能问到的事。

use std::ops::Range;
use std::time::Duration;

use windows::Win32::Foundation::{HWND, LPARAM, RECT, WPARAM};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::{AccessibleObjectFromWindow, IAccessible};
use windows::Win32::UI::Controls::{
    EM_CHARFROMPOS, EM_GETFIRSTVISIBLELINE, EM_GETPASSWORDCHAR, EM_GETSEL, EM_LINEINDEX,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CBS_DROPDOWN, CBS_DROPDOWNLIST, CBS_SIMPLE, ES_MULTILINE, ES_PASSWORD, GWL_STYLE, GetClientRect, GetWindowLongPtrW,
    IsWindowUnicode, OBJID_CLIENT, SMTO_ABORTIFHUNG, SendMessageTimeoutW, WM_COPY, WM_GETTEXT, WM_NULL,
};
use windows::core::Interface;

use super::uia::{Failure, Fetched, MESSAGE_TIMEOUT, text};
use super::windows::class_name;

/// 窗口是某一种标准控件。WinForms 的类名把原来的名字夹在中间：`WindowsForms10.EDIT.app.0.34f5582_r6_ad1`。
pub(super) fn is_standard(window: HWND, class: &str) -> bool {
    class_name(window).split('.').any(|part| part.eq_ignore_ascii_case(class))
}

fn style(window: HWND) -> i32 {
    // SAFETY: 只读查询，句柄无效时返回 0。
    unsafe { GetWindowLongPtrW(window, GWL_STYLE) as i32 }
}

/// 标准的输入框是不是多行的。不是标准输入框的没有。
pub(super) fn is_multiline_edit(window: HWND) -> Option<bool> {
    is_standard(window, "Edit").then(|| style(window) & ES_MULTILINE != 0)
}

/// 标准的输入框是不是密码框。不是标准输入框的没有。
pub(super) fn is_password_edit(window: HWND) -> Option<bool> {
    is_standard(window, "Edit").then(|| style(window) & ES_PASSWORD != 0)
}

/// 只能从列表里选、不能打字的组合框。
pub(super) fn is_drop_down_list(window: HWND) -> bool {
    const KIND: i32 = CBS_SIMPLE | CBS_DROPDOWN | CBS_DROPDOWNLIST;
    is_standard(window, "ComboBox") && style(window) & KIND == CBS_DROPDOWNLIST
}

/// 控件有几个孩子。
pub(super) fn child_count(window: HWND) -> Option<i32> {
    // SAFETY: 只读查询。
    unsafe { accessible(window)?.accChildCount() }.ok()
}

/// 窗口的内容在旧式辅助功能（MSAA）里的对象。它与它的调用没有时限，先确认窗口在处理消息（[`is_responding`]）。
pub(super) fn accessible(window: HWND) -> Option<IAccessible> {
    let mut object = std::ptr::null_mut();
    // SAFETY: 输出指针有效；成功时得到的引用归 `IAccessible`，离开时释放。
    unsafe {
        AccessibleObjectFromWindow(window, OBJID_CLIENT.0 as u32, &IAccessible::IID, &mut object).ok()?;
        (!object.is_null()).then(|| IAccessible::from_raw(object))
    }
}

/// `CHILDID_SELF`：对象自己。
pub(super) fn itself() -> VARIANT {
    VARIANT::from(0i32)
}

/// 标准的输入框，而且位置是按 UTF-16 码元数的。旧式（非 Unicode）窗口按字节数，对不上取到的文字。
pub(super) fn is_unicode_edit(window: HWND) -> bool {
    // SAFETY: 句柄可以无效。
    is_standard(window, "Edit") && unsafe { IsWindowUnicode(window) }.as_bool()
}

/// 多行输入框里看得见的那些行，在全文里的位置（UTF-16 码元）。
pub(super) fn visible_characters(window: HWND) -> Option<Range<usize>> {
    if !is_unicode_edit(window) {
        return None;
    }
    let mut area = RECT::default();
    // SAFETY: 输出指针有效。
    unsafe { GetClientRect(window, &mut area) }.ok()?;
    let first = ask(window, EM_GETFIRSTVISIBLELINE, 0, 0).ok()?;
    // 回答的高 16 位是左下角那个字所在的行号的低 16 位。
    let corner = ask(window, EM_CHARFROMPOS, 0, (area.bottom - 1) << 16).ok()?;
    let last = first + (((corner >> 16) - first) & 0xffff);
    let start = ask(window, EM_LINEINDEX, first, 0).ok()?;
    let end = ask(window, EM_LINEINDEX, last + 1, 0).ok()?;
    Some(usize::try_from(start).ok()?..usize::try_from(end).unwrap_or(usize::MAX))
}

/// 选中的是哪一段，按控件自己的数法。标准的输入框之外，自己画文字的编辑器也常常答得上来（Scintilla，例如 Notepad++）。
/// 没有选中什么、只有光标、不认得这个消息的都是空的一段。
pub(super) fn selection(window: HWND) -> Fetched<Range<usize>> {
    let (mut start, mut end) = (0u32, 0u32);
    let (wide, long) = (WPARAM((&raw mut start) as usize), LPARAM((&raw mut end) as isize));
    // SAFETY: 两个输出指针在调用期间有效。这是系统定义的消息，跨进程时由系统转交它们指向的内容。
    let answer = unsafe { send(window, EM_GETSEL, wide, long) }?;
    // 不认得这个消息的窗口那边，系统会交回没有意义的数（WPF 的窗口就是），要与返回值对得上才算：
    // 低 16 位是起点，高 16 位是终点；放不下时有的回答 -1，有的照样截断。
    let is_known = answer == -1 || answer as u32 == (end << 16 | start & 0xffff);
    Ok(if is_known && start < end { start as usize..end as usize } else { 0..0 })
}

/// 标准的输入框里选中的文字，最多 `most` 个 UTF-16 码元。没有选中什么的没有，位置太靠后的也没有：文字只能从头取起。
pub(super) fn selected_text(window: HWND, most: usize) -> Fetched<Option<String>> {
    const DEEPEST: usize = 4_000_000;
    let range = selection(window)?;
    let end = range.end.min(range.start.saturating_add(most));
    if range.is_empty() || end > DEEPEST {
        return Ok(None);
    }
    let mut units = vec![0u16; end + 1];
    let (wide, long) = (WPARAM(units.len()), LPARAM(units.as_mut_ptr() as isize));
    // SAFETY: 缓冲区的长度照实给出，含结尾的 0。这是系统定义的消息，跨进程时由系统转交文字。
    let length = unsafe { send(window, WM_GETTEXT, wide, long) }?;
    units.truncate(usize::try_from(length).unwrap_or(0));
    let selected = slice(&units, range.start..end);
    Ok((!selected.is_empty()).then(|| text(selected)))
}

/// 把输入显示成掩码。
pub(super) fn has_mask(window: HWND) -> Fetched<bool> {
    Ok(ask(window, EM_GETPASSWORDCHAR, 0, 0)? != 0)
}

/// 让控件把选中的内容复制到剪贴板。不认得这个消息的什么都不做。没有在 `limit` 之内做完时返回假：还没有开始的由系统撤回，
/// 已经开始的之后才做完。
pub(super) fn copy(window: HWND, limit: Duration) -> bool {
    // SAFETY: 没有参数。
    unsafe { send_within(window, WM_COPY, WPARAM(0), LPARAM(0), limit) }.is_ok()
}

/// 窗口的线程还在处理消息。
pub(super) fn is_responding(window: HWND) -> bool {
    ask(window, WM_NULL, 0, 0).is_ok()
}

/// 向控件问一个数。参数里没有指针，可以跨进程发。
fn ask(window: HWND, message: u32, wide: i32, long: i32) -> Fetched<i32> {
    // SAFETY: 两个参数都是数。
    unsafe { send(window, message, WPARAM(wide as usize), LPARAM(long as isize)) }
}

/// # Safety
///
/// 参数里有指针时，要指向 `message` 规定的内容，而且它是系统会跨进程转交的消息。
unsafe fn send(window: HWND, message: u32, wide: WPARAM, long: LPARAM) -> Fetched<i32> {
    // SAFETY: 由调用方保证。
    unsafe { send_within(window, message, wide, long, MESSAGE_TIMEOUT) }
}

/// # Safety
///
/// 见 [`send`]。
unsafe fn send_within(window: HWND, message: u32, wide: WPARAM, long: LPARAM, limit: Duration) -> Fetched<i32> {
    let mut answer = 0usize;
    // SAFETY: 由调用方保证；输出指针有效。
    let sent = unsafe {
        SendMessageTimeoutW(window, message, wide, long, SMTO_ABORTIFHUNG, limit.as_millis() as u32, Some(&mut answer))
    };
    if sent.0 == 0 { Err(Failure::Unresponsive) } else { Ok(answer as i32) }
}

/// 取一段，超出的部分不算：读到位置之后文字可能变短了。
pub(super) fn slice(units: &[u16], range: Range<usize>) -> &[u16] {
    let end = range.end.min(units.len());
    &units[range.start.min(end)..end]
}

#[cfg(test)]
pub(super) mod tests {
    use std::sync::mpsc::channel;
    use std::thread::JoinHandle;

    use windows::Win32::Foundation::LRESULT;
    use windows::Win32::UI::Controls::{EM_SETPASSWORDCHAR, EM_SETSEL};
    use windows::Win32::UI::WindowsAndMessaging::{
        CallWindowProcW, CreateWindowExW, DispatchMessageW, GCLP_WNDPROC, GWLP_USERDATA, GWLP_WNDPROC,
        GetClassLongPtrW, GetMessageW, HWND_MESSAGE, MSG, PostMessageW, SendMessageW, SetWindowLongPtrW,
        SetWindowTextW, WINDOW_EX_STYLE, WINDOW_STYLE, WM_APP, WM_QUIT, WNDPROC,
    };
    use windows::core::{HSTRING, w};

    use super::super::windows::{window_handle, window_id};
    use super::*;

    /// 另一条线程上的一个输入框，看不见。
    pub struct Edit {
        id: u32,
        thread: Option<JoinHandle<()>>,
    }

    impl Edit {
        /// 多行的输入框，选中 `selected`。
        pub fn new(text: &str, selected: Range<usize>) -> Self {
            Self::open(text, ES_MULTILINE, selected, Duration::ZERO)
        }

        /// 收到 `WM_COPY` 之后过 `delay` 才去复制。
        pub fn slow(text: &str, selected: Range<usize>, delay: Duration) -> Self {
            Self::open(text, ES_MULTILINE, selected, delay)
        }

        fn open(text: &str, style: i32, selected: Range<usize>, delay: Duration) -> Self {
            let (report, window) = channel();
            let text = HSTRING::from(text);
            let thread = std::thread::spawn(move || {
                // SAFETY: 窗口与消息循环在同一条线程上，用完随线程销毁。
                unsafe {
                    let edit = CreateWindowExW(
                        WINDOW_EX_STYLE(0),
                        w!("EDIT"),
                        None,
                        WINDOW_STYLE(style as u32),
                        0,
                        0,
                        200,
                        100,
                        Some(HWND_MESSAGE),
                        None,
                        None,
                        None,
                    )
                    .expect("an edit control");
                    // 创建时给不了超过 65535 个字的。
                    SetWindowTextW(edit, &text).expect("the text is set");
                    SendMessageW(edit, EM_SETSEL, Some(WPARAM(selected.start)), Some(LPARAM(selected.end as isize)));
                    SetWindowLongPtrW(edit, GWLP_USERDATA, delay.as_millis() as isize);
                    SetWindowLongPtrW(edit, GWLP_WNDPROC, handle_slowly as *const () as isize);
                    report.send(window_id(edit)).expect("someone is waiting");
                    let mut message = MSG::default();
                    while GetMessageW(&mut message, None, 0, 0).as_bool() {
                        if message.message == WM_APP {
                            std::thread::sleep(Duration::from_millis(message.wParam.0 as u64));
                        } else {
                            DispatchMessageW(&message);
                        }
                    }
                }
            });
            Self { id: window.recv().expect("the control"), thread: Some(thread) }
        }

        pub fn window(&self) -> HWND {
            window_handle(self.id)
        }

        /// 接下来这么久不处理消息。
        pub fn stall(&self, duration: Duration) {
            self.post(WM_APP, duration.as_millis() as usize);
            // 等它取到这条消息，之后发去的都要等。
            std::thread::sleep(Duration::from_millis(30));
        }

        fn post(&self, message: u32, value: usize) {
            // SAFETY: 参数都是数。
            unsafe { PostMessageW(Some(self.window()), message, WPARAM(value), LPARAM(0)) }.expect("posted");
        }
    }

    unsafe extern "system" fn handle_slowly(window: HWND, message: u32, wide: WPARAM, long: LPARAM) -> LRESULT {
        // SAFETY: 由系统在窗口的线程上调用；`EDIT` 类登记的过程就是这个窗口原来的过程。
        unsafe {
            if message == WM_COPY {
                std::thread::sleep(Duration::from_millis(GetWindowLongPtrW(window, GWLP_USERDATA) as u64));
            }
            let original = std::mem::transmute::<usize, WNDPROC>(GetClassLongPtrW(window, GCLP_WNDPROC));
            CallWindowProcW(original, window, message, wide, long)
        }
    }

    impl Drop for Edit {
        fn drop(&mut self) {
            self.post(WM_QUIT, 0);
            let _ = self.thread.take().map(JoinHandle::join);
        }
    }

    #[test]
    fn a_slice_stays_inside_the_text() {
        assert_eq!(slice(&[1, 2, 3, 4], 1..3), [2, 3]);
        assert_eq!(slice(&[1, 2, 3, 4], 2..usize::MAX), [3, 4]);
        assert!(slice(&[1, 2], 5..9).is_empty());
        assert!(slice(&[1, 2], 5..usize::MAX).is_empty());
    }

    #[test]
    fn an_edit_control_gives_its_selected_text() {
        let text = "first line\r\n第二行 🙂 end\r\nthird";
        let edit = Edit::new(text, 6..19);
        assert!(is_unicode_edit(edit.window()));
        assert_eq!(selection(edit.window()), Ok(6..19));
        assert_eq!(selected_text(edit.window(), 100), Ok(Some("line\n第二行 🙂 ".into())));
        // 只取开头的几个。
        assert_eq!(selected_text(edit.window(), 4), Ok(Some("line".into())));

        let caret = Edit::new(text, 3..3);
        assert_eq!((selection(caret.window()), selected_text(caret.window(), 100)), (Ok(0..0), Ok(None)));
        let all = Edit::new(text, 0..text.encode_utf16().count());
        assert_eq!(selected_text(all.window(), 100), Ok(Some(text.replace("\r\n", "\n"))));
    }

    #[test]
    fn a_position_beyond_sixteen_bits_is_still_a_selection() {
        let text = "0123456789".repeat(10_000);
        let edit = Edit::open(&text, 0, 70_001..70_006, Duration::ZERO);
        assert_eq!(selection(edit.window()), Ok(70_001..70_006));
        assert_eq!(selected_text(edit.window(), 100), Ok(Some("12345".into())));
    }

    /// 判断密码框只看样式，不必问应用：掩码是后来才设上的，样式也会跟着变。
    #[test]
    fn a_mask_that_is_set_later_makes_a_password_edit() {
        let edit = Edit::open("synthetic secret", 0, 0..4, Duration::ZERO);
        let state = || (is_password_edit(edit.window()), has_mask(edit.window()));
        assert_eq!(state(), (Some(false), Ok(false)));
        ask(edit.window(), EM_SETPASSWORDCHAR, i32::from(b'*'), 0).expect("an answer");
        assert_eq!(state(), (Some(true), Ok(true)));
        ask(edit.window(), EM_SETPASSWORDCHAR, 0, 0).expect("an answer");
        assert_eq!(state(), (Some(false), Ok(false)));
    }

    #[test]
    fn a_control_that_does_not_answer_is_not_waited_for() {
        let edit = Edit::new("selected words", 0..8);
        edit.stall(Duration::from_millis(600));
        let started = std::time::Instant::now();
        assert_eq!(selected_text(edit.window(), 100), Err(Failure::Unresponsive));
        assert!(started.elapsed() < Duration::from_millis(500), "{:?}", started.elapsed());
    }
}
