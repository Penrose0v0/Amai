//! 网页里选中的文字（Chromium：浏览器、Electron、WebView2；以及 Firefox），经 IAccessible2 读取。
//!
//! UI Automation 的文字模式也给得出文字，但 Chromium 会把它当作有屏幕阅读器在用（见 [`super::engine`]），Firefox 给的
//! 段落之间没有换行。IAccessible2 没有这两个问题。跨进程的代理是系统自带的（`ia2comproxy.dll`），不需要安装什么。
//!
//! 一个元素的文字里，嵌在其中的每个元素（段落、列表、链接……）只占一个 U+FFFC。所以从有选区的元素开始，逐个走进去，取它们
//! 各自被选中的那一段再拼起来。一次往返约 0.05 毫秒，一个嵌入的元素要问七八次。

use std::ffi::c_void;
use std::time::Instant;

use windows::Win32::Foundation::{HWND, LPARAM, TRUE};
use windows::Win32::System::Com::{IDispatch, IServiceProvider};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::{
    AccessibleObjectFromWindow, IAccessible, IAccessible_Vtbl, ROLE_SYSTEM_DOCUMENT,
};
use windows::Win32::UI::WindowsAndMessaging::{
    EnumChildWindows, IsWindowVisible, OBJID_CLIENT, STATE_SYSTEM_PROTECTED,
};
use windows::core::{BOOL, BSTR, GUID, HRESULT, IUnknown, Interface, interface_decl};

use super::engine::Engine;
use super::windows::class_name;
use super::{controls, uia};

/// 嵌入的元素在文字里的占位符。
const OBJECT: u16 = 0xFFFC;

/// 网页（或浏览器自己的界面）里的一处：有键盘焦点的元素，没有焦点时是整个页面。
#[derive(Clone)]
pub(super) struct Place(IAccessible);

/// 在一处看到的。
pub(super) enum Found {
    Text(String),
    /// 在密码框里。
    Secure,
    Nothing,
}

impl Place {
    /// `window` 里有键盘焦点的地方。`window` 是网页引擎的窗口。应用没有回应时是错误。
    pub fn focused(window: HWND) -> uia::Fetched<Option<Self>> {
        /// 窗口、页面、嵌着的页面各给出自己里面的那一级。
        const LEVELS: usize = 8;
        // 下面的调用没有时限，先确认它在处理消息。
        if !controls::is_responding(window) {
            return Err(uia::Failure::Unresponsive);
        }
        let Some(mut current) = accessible(window) else { return Ok(None) };
        for _ in 0..LEVELS {
            // SAFETY: 只读查询。焦点就是它自己时给出的不是对象。
            let next = unsafe { current.accFocus() }.ok().and_then(|focus| IDispatch::try_from(&focus).ok());
            let Some(next) = next.and_then(|next| next.cast::<IAccessible>().ok()) else { break };
            current = next;
        }
        Ok(Some(Self(current)))
    }

    /// 窗口里看得见的各个页面。应用不在前台、又没有见过它的焦点时，只能这样找。
    pub fn pages(window: HWND) -> uia::Fetched<Vec<Self>> {
        // Firefox 的页面没有自己的窗口。
        let is_whole = Engine::of_class(&class_name(window)) == Some(Engine::Gecko);
        let mut pages: Vec<HWND> = is_whole.then_some(window).into_iter().collect();
        // SAFETY: 回调只在调用期间执行，`pages` 在这期间独占地交给它。返回值没有意义。
        let _ = unsafe { EnumChildWindows(Some(window), Some(collect_page), LPARAM(&raw mut pages as isize)) };
        let places = pages.into_iter().map(Self::focused).collect::<uia::Fetched<Vec<_>>>()?;
        Ok(places.into_iter().flatten().collect())
    }

    /// 问一遍读选区时要问的，好让应用开始准备；不取文字。
    pub fn prepare(&self) {
        let _ = (is_password(&self.0), hypertext(&self.0).as_ref().and_then(selected_range));
    }

    /// 这里选中的文字，约 `max` 个字。这个元素自己没有的话，看包着它的，直到整个页面：选区可以在页面别处，而焦点留在一个输入框上。
    pub fn selection(&self, max: usize, deadline: Instant) -> Found {
        const LEVELS: usize = 16;
        let mut current = self.0.clone();
        for _ in 0..LEVELS {
            if is_password(&current) {
                return Found::Secure;
            }
            if let Some(node) = hypertext(&current)
                && let Some(range) = selected_range(&node)
            {
                let mut found = Assembly { text: String::new(), gap: Gap::None, room: max, deadline };
                found.add_selected(&node, range, 0);
                return if found.text.is_empty() { Found::Nothing } else { Found::Text(found.text) };
            }
            if role(&current) == Some(ROLE_SYSTEM_DOCUMENT) {
                break;
            }
            // SAFETY: 只读查询。
            let parent = unsafe { current.accParent() }.and_then(|parent| parent.cast::<IAccessible>());
            let Ok(parent) = parent else { break };
            current = parent;
        }
        Found::Nothing
    }
}

unsafe extern "system" fn collect_page(window: HWND, pages: LPARAM) -> BOOL {
    // SAFETY: 句柄来自枚举。
    if class_name(window) == "Chrome_RenderWidgetHostHWND" && unsafe { IsWindowVisible(window) }.as_bool() {
        // SAFETY: `pages` 是 `Place::pages` 里那个清单的地址，枚举期间没有别的引用。
        unsafe { &mut *(pages.0 as *mut Vec<HWND>) }.push(window);
    }
    TRUE
}

// MARK: 拼起来

struct Assembly {
    text: String,
    /// 下一段文字与前面隔着什么。
    gap: Gap,
    /// 还能放多少个字。
    room: usize,
    deadline: Instant,
}

/// 从小到大：外层隔着一行时，里面隔着的只是一格，也算一行。
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Gap {
    None,
    /// 表格的下一格。
    Cell,
    Line,
}

impl Assembly {
    /// 网页可以嵌得很深，但不会没有尽头。
    const MOST_LEVELS: usize = 100;

    fn add_selected(&mut self, node: &IAccessibleHypertext, (start, end): (i32, i32), level: usize) {
        // 一个字最多两个码元。
        let end = end.min(start.saturating_add(i32::try_from(2 * self.room).unwrap_or(i32::MAX)));
        let mut units = BSTR::new();
        // SAFETY: 输出指针有效，得到的字符串归 `units`。
        if unsafe { node.text(start, end, &mut units) }.is_err() {
            return;
        }
        let mut offset = start;
        for (index, run) in units.split(|unit| *unit == OBJECT).enumerate() {
            if index > 0 {
                if self.room == 0 || Instant::now() >= self.deadline {
                    return;
                }
                if level < Self::MOST_LEVELS
                    && let Some(embedded) = embedded(node, offset)
                {
                    self.add_embedded(&embedded, level + 1);
                }
                offset += 1;
            }
            self.add_run(run);
            offset += run.len() as i32;
        }
    }

    fn add_embedded(&mut self, element: &Accessible2, level: usize) {
        if is_password(&element.0) {
            return;
        }
        let gap = element.gap();
        self.gap = self.gap.max(gap);
        if let Ok(node) = element.0.cast::<IAccessibleHypertext>()
            && let Some(range) = selected_range(&node)
        {
            self.add_selected(&node, range, level);
        }
        self.gap = self.gap.max(gap);
    }

    fn add_run(&mut self, run: &[u16]) {
        if run.is_empty() {
            return;
        }
        match std::mem::replace(&mut self.gap, Gap::None) {
            _ if self.text.is_empty() || self.text.ends_with('\n') => {}
            Gap::None => {}
            Gap::Cell => self.text.push('\t'),
            Gap::Line => self.text.push('\n'),
        }
        let run = uia::text(run);
        self.room = self.room.saturating_sub(run.chars().count());
        self.text.push_str(&run);
    }
}

// MARK: 接口

interface_decl! {
    // 接在 IAccessibleText 的十九个方法后面，只用到其中几个。顺序就是方法表里的位置。
    unsafe trait IAccessibleHypertext(IAccessibleHypertext_Vtbl, IAccessibleHypertext_Impl): IUnknown
        = 0x6b4f8bbf_f1f2_418a_b35e_a195bc4103b9
    {
        unsafe fn add_selection(&self, start: i32, end: i32) -> HRESULT;
        unsafe fn attributes(&self, offset: i32, start: *mut i32, end: *mut i32, attributes: *mut BSTR) -> HRESULT;
        unsafe fn caret_offset(&self, offset: *mut i32) -> HRESULT;
        unsafe fn character_extents(&self, offset: i32, kind: i32, x: *mut i32, y: *mut i32, width: *mut i32, height: *mut i32) -> HRESULT;
        unsafe fn n_selections(&self, count: *mut i32) -> HRESULT;
        unsafe fn offset_at_point(&self, x: i32, y: i32, kind: i32, offset: *mut i32) -> HRESULT;
        unsafe fn selection(&self, index: i32, start: *mut i32, end: *mut i32) -> HRESULT;
        unsafe fn text(&self, start: i32, end: i32, text: *mut BSTR) -> HRESULT;
        unsafe fn text_before_offset(&self, offset: i32, kind: i32, start: *mut i32, end: *mut i32, text: *mut BSTR) -> HRESULT;
        unsafe fn text_after_offset(&self, offset: i32, kind: i32, start: *mut i32, end: *mut i32, text: *mut BSTR) -> HRESULT;
        unsafe fn text_at_offset(&self, offset: i32, kind: i32, start: *mut i32, end: *mut i32, text: *mut BSTR) -> HRESULT;
        unsafe fn remove_selection(&self, index: i32) -> HRESULT;
        unsafe fn set_caret_offset(&self, offset: i32) -> HRESULT;
        unsafe fn set_selection(&self, index: i32, start: i32, end: i32) -> HRESULT;
        unsafe fn n_characters(&self, count: *mut i32) -> HRESULT;
        unsafe fn scroll_substring_to(&self, start: i32, end: i32, kind: i32) -> HRESULT;
        unsafe fn scroll_substring_to_point(&self, start: i32, end: i32, kind: i32, x: i32, y: i32) -> HRESULT;
        unsafe fn new_text(&self, segment: *mut c_void) -> HRESULT;
        unsafe fn old_text(&self, segment: *mut c_void) -> HRESULT;
        unsafe fn n_hyperlinks(&self, count: *mut i32) -> HRESULT;
        unsafe fn hyperlink(&self, index: i32, link: *mut Option<IUnknown>) -> HRESULT;
        unsafe fn hyperlink_index(&self, offset: i32, index: *mut i32) -> HRESULT;
    }
}

/// `IAccessible2`：继承 `IAccessible`，多出来的方法里只用到最后一个。
struct Accessible2(IAccessible);

#[repr(C)]
struct Accessible2Methods {
    accessible: IAccessible_Vtbl,
    others: [usize; 17],
    attributes: unsafe extern "system" fn(object: *mut c_void, attributes: *mut BSTR) -> HRESULT,
}

impl Accessible2 {
    const IID: GUID = GUID::from_u128(0xe89f726e_c4f4_4c19_bb19_b647d7fa8478);

    fn of(object: &IUnknown) -> Option<Self> {
        let mut found = std::ptr::null_mut();
        // SAFETY: 成功时得到的引用归 `IAccessible`，离开时释放；`IAccessible2` 的方法表以它的开头。
        unsafe {
            object.query(&Self::IID, &mut found).ok().ok()?;
            (!found.is_null()).then(|| Self(IAccessible::from_raw(found)))
        }
    }

    /// 与前后的文字隔着什么。
    fn gap(&self) -> Gap {
        let mut attributes = BSTR::new();
        let object = self.0.as_raw();
        // SAFETY: 这个指针由 `of` 按 `IAccessible2` 取得，它的方法表就是 `Accessible2Methods`；输出指针有效。
        let read = unsafe {
            let methods = &**object.cast::<*const Accessible2Methods>();
            (methods.attributes)(object, &mut attributes)
        };
        if read.is_ok() { gap(&String::from_utf16_lossy(&attributes)) } else { Gap::Line }
    }
}

/// 属性的写法是 `名字:值;名字:值;`，`display` 是 CSS 里的那个。
fn gap(attributes: &str) -> Gap {
    match attributes.split(';').find_map(|attribute| attribute.strip_prefix("display:")) {
        Some("table-cell") => Gap::Cell,
        Some(display) if display.starts_with("inline") || display.starts_with("ruby") || display == "contents" => {
            Gap::None
        }
        _ => Gap::Line,
    }
}

fn accessible(window: HWND) -> Option<IAccessible> {
    let mut object = std::ptr::null_mut();
    // SAFETY: 输出指针有效；成功时得到的引用归 `IAccessible`，离开时释放。
    unsafe {
        AccessibleObjectFromWindow(window, OBJID_CLIENT.0 as u32, &IAccessible::IID, &mut object).ok()?;
        (!object.is_null()).then(|| IAccessible::from_raw(object))
    }
}

fn hypertext(object: &IAccessible) -> Option<IAccessibleHypertext> {
    // 由窗口得到的对象外面包着一层系统的，不能直接问别的接口。
    let provider = object.cast::<IServiceProvider>().ok()?;
    // SAFETY: 只取得另一个接口。
    unsafe { provider.QueryService(&IAccessible::IID) }.ok()
}

/// 选中的那一段。没有选中、只有光标时没有。
fn selected_range(node: &IAccessibleHypertext) -> Option<(i32, i32)> {
    let (mut start, mut end) = (0, 0);
    // SAFETY: 输出指针有效。
    unsafe { node.selection(0, &mut start, &mut end) }.ok().ok()?;
    (start != end).then_some((start.min(end), start.max(end)))
}

/// 文字的这个位置上嵌着的元素。
fn embedded(node: &IAccessibleHypertext, offset: i32) -> Option<Accessible2> {
    let (mut index, mut link) = (-1, None);
    // SAFETY: 输出指针有效，得到的引用归 `link`。
    unsafe {
        node.hyperlink_index(offset, &mut index).ok().ok()?;
        node.hyperlink(index, &mut link).ok().ok()?;
    }
    Accessible2::of(&link?)
}

fn role(object: &IAccessible) -> Option<u32> {
    // SAFETY: 只读查询。
    let role = unsafe { object.get_accRole(&itself()) }.ok()?;
    i32::try_from(&role).ok().and_then(|role| u32::try_from(role).ok())
}

/// 读不到状态的按是处理。
fn is_password(object: &IAccessible) -> bool {
    // SAFETY: 只读查询。
    let state = unsafe { object.get_accState(&itself()) }.ok().and_then(|state| i32::try_from(&state).ok());
    state.is_none_or(|state| state as u32 & STATE_SYSTEM_PROTECTED != 0)
}

/// `CHILDID_SELF`。
fn itself() -> VARIANT {
    VARIANT::from(0i32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_separates_two_pieces_follows_the_layout() {
        for display in ["inline", "inline-block", "inline-flex", "ruby", "contents"] {
            assert_eq!(gap(&format!("tag:code;display:{display};")), Gap::None, "{display}");
        }
        assert_eq!(gap("display:table-cell;tag:td;"), Gap::Cell);
        for attributes in ["display:block;", "display:list-item;", "display:table-row;tag:tr;", "tag:p;", ""] {
            assert_eq!(gap(attributes), Gap::Line, "{attributes}");
        }

        let far = Instant::now() + std::time::Duration::from_secs(60);
        let mut row = Assembly { text: String::new(), gap: Gap::Line, room: 6, deadline: far };
        // 一行里有两格，接着是下一行。
        for (gap, run) in [(Gap::Cell, "a"), (Gap::Cell, "b"), (Gap::Line, "c"), (Gap::None, "d\r\n"), (Gap::Line, "e")]
        {
            row.gap = row.gap.max(gap);
            row.add_run(&run.encode_utf16().collect::<Vec<_>>());
        }
        assert_eq!((row.text.as_str(), row.room), ("a\tb\ncd\ne", 0));
    }

    /// 方法表是按位置取的：位置数错就会调用到别的方法。
    #[test]
    fn the_method_tables_have_the_documented_positions() {
        let slot = |offset: usize| offset / size_of::<usize>();
        // IUnknown 3 个、IDispatch 4 个、IAccessible 21 个，接着是 IAccessible2 自己的。
        assert_eq!(slot(std::mem::offset_of!(Accessible2Methods, attributes)), 3 + 4 + 21 + 17);
        assert_eq!(slot(std::mem::offset_of!(IAccessibleHypertext_Vtbl, selection)), 3 + 6);
        assert_eq!(slot(std::mem::offset_of!(IAccessibleHypertext_Vtbl, hyperlink_index)), 3 + 19 + 2);
    }
}
