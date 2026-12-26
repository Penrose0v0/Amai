//! 标准控件：从窗口的类与样式就能知道的事，以及标准消息能问到的事。

use std::ops::Range;

use windows::Win32::Foundation::{HWND, LPARAM, RECT, WPARAM};
use windows::Win32::UI::Accessibility::{AccessibleObjectFromWindow, IAccessible};
use windows::Win32::UI::Controls::{EM_CHARFROMPOS, EM_GETFIRSTVISIBLELINE, EM_LINEINDEX};
use windows::Win32::UI::WindowsAndMessaging::{
    CBS_DROPDOWN, CBS_DROPDOWNLIST, CBS_SIMPLE, ES_MULTILINE, ES_PASSWORD, GWL_STYLE, GetClientRect, GetWindowLongPtrW,
    IsWindowUnicode, OBJID_CLIENT, SMTO_ABORTIFHUNG, SendMessageTimeoutW,
};
use windows::core::Interface;

use super::uia::{Failure, Fetched, MESSAGE_TIMEOUT};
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
    let mut object = std::ptr::null_mut();
    // SAFETY: 输出指针有效；成功时得到的引用归 `IAccessible`，离开时释放。
    unsafe {
        AccessibleObjectFromWindow(window, OBJID_CLIENT.0 as u32, &IAccessible::IID, &mut object).ok()?;
        (!object.is_null()).then(|| IAccessible::from_raw(object))?.accChildCount().ok()
    }
}

/// 多行输入框里看得见的那些行，在全文里的位置（UTF-16 码元）。
pub(super) fn visible_characters(window: HWND) -> Option<Range<usize>> {
    // SAFETY: 句柄可以无效。
    if !is_standard(window, "Edit") || !unsafe { IsWindowUnicode(window) }.as_bool() {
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

/// 向标准控件问一个数。参数里没有指针，可以跨进程发。
fn ask(window: HWND, message: u32, wide: i32, long: i32) -> Fetched<i32> {
    let mut answer = 0usize;
    // SAFETY: 两个参数都是数；输出指针有效。
    let sent = unsafe {
        SendMessageTimeoutW(
            window,
            message,
            WPARAM(wide as usize),
            LPARAM(long as isize),
            SMTO_ABORTIFHUNG,
            MESSAGE_TIMEOUT.as_millis() as u32,
            Some(&mut answer),
        )
    };
    if sent.0 == 0 { Err(Failure::Unresponsive) } else { Ok(answer as i32) }
}

/// 取一段，超出的部分不算：读到位置之后文字可能变短了。
pub(super) fn slice(units: &[u16], range: Range<usize>) -> &[u16] {
    let end = range.end.min(units.len());
    &units[range.start.min(end)..end]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_slice_stays_inside_the_text() {
        assert_eq!(slice(&[1, 2, 3, 4], 1..3), [2, 3]);
        assert_eq!(slice(&[1, 2, 3, 4], 2..usize::MAX), [3, 4]);
        assert!(slice(&[1, 2], 5..9).is_empty());
        assert!(slice(&[1, 2], 5..usize::MAX).is_empty());
    }
}
