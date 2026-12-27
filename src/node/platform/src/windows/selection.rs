//! 读前台应用的窗口标题与选中的文字，只在用户主动发起交互时用。
//!
//! 按焦点所在的界面，有四种读法：
//!
//! 1. 标准的输入框：直接问它。有的框架（.NET Framework 的 WinForms）换掉了它的辅助功能实现，那里面没有选区。
//! 2. 网页（Chromium 与 Firefox）：见 [`super::web_selection`]。
//! 3. 其他原生界面：UI Automation 的文字模式。先问焦点所在的元素，再看它的孩子与包着它的。
//! 4. 控件说自己有选区，上面几种却读不出文字（自己画文字的编辑器，例如 Notepad++）：允许的话让它自己复制一次，见
//!    [`super::clipboard`]。没有选区时绝不去复制：不知道有没有选区的（自己画界面又不支持辅助功能的应用）也算没有。
//!
//! 只有前台应用说得出焦点在哪里。助手的面板打开之后，前台就是 Amai 自己了，而面板会定期重读：所以记住应用还在前台时的焦点，
//! 之后向同一处去问。
//!
//! 密码框里的选区不返回，也不复制。

use std::cell::RefCell;
use std::sync::atomic::AtomicUsize;
use std::sync::{Arc, LazyLock};
use std::time::{Duration, Instant};

use amai_node_core::platform::{FocusReading, FrontmostApp, SelectionSource};
use regex::Regex;
use windows::Win32::Foundation::HWND;
use windows::Win32::UI::Accessibility::{
    UIA_FrameworkIdPropertyId, UIA_IsPasswordPropertyId, UIA_IsTextPatternAvailablePropertyId, UIA_PROPERTY_ID,
};
use windows::Win32::UI::WindowsAndMessaging::IsHungAppWindow;

use super::engine::{Engine, OPENED, web_content};
use super::focus::Focus;
use super::frontmost::window_of;
use super::process::is_more_privileged;
use super::uia::{
    Client, ClientThread, Element, Failure, Fetched, Request, TextView, View, cached_flag, cached_text, children,
};
use super::web_selection::{Found, Place};
use super::windows::{class_name, title, window_handle, window_id};
use super::{clipboard, controls};

/// 读选区的总时限，不含复制。短于调用方等的时间：读不完时至少还给得出标题。
const READ_LIMIT: Duration = Duration::from_millis(900);
/// 应用第一次被问到网页时要做些准备，这里只等它答完第一句。
const PREPARE_LIMIT: Duration = Duration::from_millis(900);

/// 焦点元素自己给不出选区时，往下看这么多个孩子、往上看这么多层。
const CHILD_LIMIT: usize = 20;
const ANCESTOR_LIMIT: usize = 10;
/// 最多取这么多字：全选一本书时不必都搬过来，网页里还要逐个元素去问。Hub 只用开头的四千字，多取一倍，
/// 截断的地方就离用到的部分够远——不会把一个密钥切成认不出来的半截交出去。
const MOST_TEXT: usize = 8_000;

/// 由 UI Automation、IAccessible2 与控件自己的"复制"读取。
pub struct SystemSelectionSource {
    thread: ClientThread,
}

impl Default for SystemSelectionSource {
    fn default() -> Self {
        Self { thread: ClientThread::new("amai-selection", Arc::new(AtomicUsize::new(0))) }
    }
}

impl SelectionSource for SystemSelectionSource {
    /// 浏览器平时没有网页的控件树，问过之后要过一会儿才读得到。其他应用不需要。
    fn prepare(&self, app: &FrontmostApp) {
        let Some(window) = window_of(app.pid).filter(|window| can_ask(*window, app.pid)) else { return };
        if web_content(window).is_some_and(|(_, pid)| OPENED.enter(window, pid).is_some()) {
            let id = window_id(window);
            // 做不成也不要紧：读的时候还会再问。
            let _ = self.thread.call(PREPARE_LIMIT, move |_| {
                Place::pages(window_handle(id)).map(|pages| pages.iter().for_each(Place::prepare))
            });
        }
    }

    /// 通常几毫秒到几十毫秒。应用回应得慢时最长约 0.9 秒；允许复制、又确实要复制时再加约半秒。
    fn read(&self, app: &FrontmostApp, may_copy: bool) -> FocusReading {
        let Some(window) = window_of(app.pid).filter(|_| app.pid != std::process::id()) else {
            return FocusReading::default();
        };
        let mut reading =
            FocusReading { window_title: title(window).filter(|title| !title.is_empty()), ..FocusReading::default() };
        if !can_ask(window, app.pid) {
            return reading;
        }
        let (id, deadline) = (window_id(window), Instant::now() + READ_LIMIT);
        let found = self.thread.call(READ_LIMIT, move |client| find_selection(client, window_handle(id), deadline));
        let selection = found.unwrap_or(Err(Failure::Unresponsive));
        tracing::debug!(selection = describe(&selection), may_copy, "read the selection");
        match selection {
            Ok(Selection::Text(text)) => reading.selected_text = Some(text),
            Ok(Selection::Unreadable(control)) if may_copy => {
                reading.selected_text = clipboard::copy_selection(control).map(shortened);
                reading.selection_is_copied = reading.selected_text.is_some();
            }
            _ => {}
        }
        reading
    }
}

/// 自己的窗口不能问：界面线程可能正在等这次读取。
fn can_ask(window: HWND, pid: u32) -> bool {
    // SAFETY: 句柄可以无效。
    pid != std::process::id() && !is_more_privileged(pid) && !unsafe { IsHungAppWindow(window) }.as_bool()
}

// MARK: 查找选区

enum Selection {
    Text(String),
    /// 控件里有选区，读不出文字。只有这种情况可以再试复制。
    Unreadable(HWND),
    /// 在密码框里。
    Secure,
    /// 没有选中什么，或者看不出来。
    Nothing,
    /// 不知道焦点在哪里。
    NoFocus,
}

// SAFETY: 窗口句柄只是编号，可以在任意线程上使用。
unsafe impl Send for Selection {}

fn describe(selection: &Fetched<Selection>) -> &'static str {
    match selection {
        Ok(Selection::Text(_)) => "text",
        Ok(Selection::Unreadable(_)) => "unreadable",
        Ok(Selection::Secure) => "secure",
        Ok(Selection::Nothing) => "nothing",
        Ok(Selection::NoFocus) => "no focus",
        Err(_) => "unresponsive",
    }
}

/// 键盘焦点所在的地方。
#[derive(Clone)]
enum Focused {
    /// 标准的输入框。
    Edit(HWND),
    /// 其他原生界面的元素。
    Element(Element),
    /// 网页里的一处。
    Page(Place),
}

thread_local! {
    /// 最近一次读取时，那个窗口的焦点在哪里。只留一个，下一次读取时换掉。
    static LAST: RefCell<Option<(HWND, Focused)>> = const { RefCell::new(None) };
}

/// 出错只有一种可能：应用没有在时限内回应。
fn find_selection(client: &Client, window: HWND, deadline: Instant) -> Fetched<Selection> {
    let Ok(requests) = Requests::new(client) else { return Ok(Selection::Nothing) };
    let now = Focus::now().filter(|focus| focus.front == window);
    let focused = match now {
        Some(focus) => {
            let focused = focused_place(client, &requests, focus)?;
            LAST.set(focused.clone().map(|focused| (window, focused)));
            focused
        }
        None => LAST.with_borrow(|last| last.clone().filter(|(known, _)| *known == window).map(|(_, focused)| focused)),
    };
    // 记住的那一处这次还没有问过应用，而网页的查询自己没有时限。
    if now.is_none() && !controls::is_responding(window) {
        return Err(Failure::Unresponsive);
    }
    let found = match focused {
        Some(Focused::Edit(control)) => selection_of_edit(control)?,
        Some(Focused::Page(place)) => place.selection(MOST_TEXT, deadline),
        Some(Focused::Element(element)) => search_around(client, &requests, element, deadline)?,
        None if now.is_none() && web_content(window).is_some() => search_pages(window, deadline)?,
        None => return Ok(Selection::NoFocus),
    };
    Ok(match found {
        Found::Text(text) if has_content(&text) => Selection::Text(shortened(text)),
        Found::Secure => Selection::Secure,
        Found::Text(_) | Found::Nothing => {
            let control = now.and_then(|focus| focus.control);
            control.filter(|control| can_copy(*control)).map_or(Selection::Nothing, Selection::Unreadable)
        }
    })
}

/// 前台窗口里有键盘焦点的地方。
fn focused_place(client: &Client, requests: &Requests, focus: Focus) -> Fetched<Option<Focused>> {
    if let Some(control) = focus.control.filter(|control| controls::is_unicode_edit(*control)) {
        return Ok(Some(Focused::Edit(control)));
    }
    let is_web = |control: &HWND| Engine::of_class(&class_name(*control)).is_some();
    if let Some(control) = focus.control.filter(is_web) {
        let is_open = web_content(focus.front).is_some_and(|(_, pid)| OPENED.enter(focus.front, pid).is_some());
        return if is_open { Ok(Place::focused(control)?.map(Focused::Page)) } else { Ok(None) };
    }
    let element = match client.focused(&requests.element) {
        Ok(element) => element,
        Err(Failure::Unresponsive) => return Err(Failure::Unresponsive),
        Err(Failure::Gone | Failure::Broken) => return Ok(None),
    };
    // 问的过程中换了窗口的话，答的是另一个窗口里的。
    Ok((Focus::now() == Some(focus)).then_some(Focused::Element(element)))
}

fn search_pages(window: HWND, deadline: Instant) -> Fetched<Found> {
    for page in Place::pages(window)? {
        let found = page.selection(MOST_TEXT, deadline);
        if !matches!(found, Found::Nothing) {
            return Ok(found);
        }
    }
    Ok(Found::Nothing)
}

// MARK: 原生界面

fn selection_of_edit(control: HWND) -> Fetched<Found> {
    if controls::is_password_edit(control) != Some(false) {
        return Ok(Found::Secure);
    }
    Ok(controls::selected_text(control, MOST_TEXT)?.map_or(Found::Nothing, Found::Text))
}

const PROPERTIES: [UIA_PROPERTY_ID; 3] =
    [UIA_IsPasswordPropertyId, UIA_IsTextPatternAvailablePropertyId, UIA_FrameworkIdPropertyId];

struct Requests {
    element: Request,
    children: Request,
}

impl Requests {
    fn new(client: &Client) -> Fetched<Self> {
        Ok(Self {
            element: client.element_request(View::Control, &PROPERTIES)?,
            children: client.children_request(View::Control, &PROPERTIES)?,
        })
    }
}

/// 有焦点的元素，然后是它的孩子，再是包着它的各层。
fn search_around(client: &Client, requests: &Requests, focused: Element, deadline: Instant) -> Fetched<Found> {
    if is_password(&focused) {
        return Ok(Found::Secure);
    }
    if let Some(found) = selection_in(&focused)? {
        return Ok(found);
    }
    for child in children(&focused, &requests.children)?.iter().take(CHILD_LIMIT) {
        if !is_password(child)
            && let Some(found @ Found::Text(_)) = selection_in(child)?
        {
            return Ok(found);
        }
    }
    let walker = client.walker(View::Control)?;
    let mut current = focused;
    for _ in 0..ANCESTOR_LIMIT {
        if Instant::now() >= deadline {
            return Err(Failure::Unresponsive);
        }
        // SAFETY: 元素与请求都在当前线程上。
        let Ok(parent) = (unsafe { walker.GetParentElementBuildCache(&current, &requests.element) }) else { break };
        if is_password(&parent) {
            return Ok(Found::Secure);
        }
        if let Some(found) = selection_in(&parent)? {
            return Ok(found);
        }
        current = parent;
    }
    Ok(Found::Nothing)
}

fn is_password(element: &Element) -> bool {
    // SAFETY: 读取随元素一起取回的缓存。万一读不到，按密码框处理。
    unsafe { element.CachedIsPassword() }.map_or(true, |value| value.as_bool())
}

/// 一个元素的选区。不支持文字模式的没有；支持的说了算，不必再看别的元素。
fn selection_in(element: &Element) -> Fetched<Option<Found>> {
    // 没有自己窗口的网页引擎：问了就会让它进入完整的辅助模式。
    let framework = cached_text(element, UIA_FrameworkIdPropertyId);
    if framework.and_then(|framework| Engine::of_framework(&framework)) == Some(Engine::Chromium)
        || !cached_flag(element, UIA_IsTextPatternAvailablePropertyId)
    {
        return Ok(None);
    }
    let Some(view) = TextView::of(element)? else { return Ok(None) };
    Ok(Some(view.selected(MOST_TEXT as i32)?.map_or(Found::Nothing, Found::Text)))
}

/// 控件说自己里面有选区，而且复制得了：不是密码框，也没有长到会让它停顿。
fn can_copy(control: HWND) -> bool {
    const MOST_LENGTH: usize = 1_000_000;
    controls::selection(control).is_ok_and(|range| (1..=MOST_LENGTH).contains(&range.len()))
        && controls::has_mask(control) == Ok(false)
}

// MARK: 文字

/// 有没有能读的文字。空白、控制字符、不可见字符与附件的占位符（U+FFFC）不算；只有圆点的是密码框的掩码，也不算。
pub(super) fn has_content(text: &str) -> bool {
    static CONTENT: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"[^\s\p{Cc}\p{Cf}\p{Default_Ignorable_Code_Point}\x{FFFC}\x{2022}\x{25CF}]")
            .expect("a valid pattern")
    });
    CONTENT.is_match(text)
}

fn shortened(mut text: String) -> String {
    if let Some((end, _)) = text.char_indices().nth(MOST_TEXT) {
        text.truncate(end);
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invisible_text_is_not_content() {
        for text in ["hello", " 你好 ", "\u{FFFC} caption", "0", "🙂"] {
            assert!(has_content(text), "{text:?}");
        }
        for text in ["", " \n\t", "\u{FFFC}", "\u{200B}\u{FEFF}", "\u{AD}", "••••", "●●", "\u{85}\u{2028}"]
        {
            assert!(!has_content(text), "{text:?}");
        }
    }

    #[test]
    fn long_selections_are_cut_between_characters() {
        assert_eq!(shortened("短的".into()), "短的");
        let long = shortened("🙂".repeat(MOST_TEXT + 5));
        assert_eq!(long.chars().count(), MOST_TEXT);
        assert!(long.chars().all(|character| character == '🙂'));
    }

    #[test]
    fn nothing_is_read_from_the_own_process_or_one_that_is_gone() {
        let source = SystemSelectionSource::default();
        for pid in [std::process::id(), 0, u32::MAX] {
            let app = FrontmostApp { name: None, app_id: None, pid };
            source.prepare(&app);
            assert!(source.read(&app, true) == FocusReading::default());
        }
    }
}
