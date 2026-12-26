//! 网页里选中的文字（Chromium：浏览器、Electron、WebView2；以及 Firefox），经 IAccessible2 读取。
//!
//! UI Automation 的文字模式也给得出文字，但 Chromium 会把它当作有屏幕阅读器在用（见 [`super::engine`]），Firefox 给的
//! 段落之间没有换行。IAccessible2 没有这两个问题。跨进程的代理是系统自带的（`ia2comproxy.dll`），不需要安装什么。
//!
//! 一个元素的文字里，嵌在其中的每个元素（段落、列表、链接……）只占一个 U+FFFC。所以从有选区的元素开始，逐个走进去，取它们
//! 各自被选中的那一段再拼起来。一次往返约 0.05 毫秒，一个嵌入的元素要问七八次。
//!
//! 没有特别含义的元素（`<span>`）不算嵌入的，它们的文字直接接在一起；Chromium 又不给行内块旁边的空白。于是一排标签、一行里的
//! 名字与数值都会连成一个词。画出来是分开的，所以按孩子的位置补：同一行里隔开了的补一个空格，另起一行的换行。

use std::ffi::c_void;
use std::time::Instant;

use windows::Win32::Foundation::{HWND, LPARAM, TRUE};
use windows::Win32::System::Com::{IDispatch, IServiceProvider};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::{IAccessible, IAccessible_Vtbl, ROLE_SYSTEM_DOCUMENT};
use windows::Win32::UI::WindowsAndMessaging::{EnumChildWindows, IsWindowVisible, STATE_SYSTEM_PROTECTED};
use windows::core::{BOOL, BSTR, GUID, HRESULT, IUnknown, Interface, interface_decl};

use super::controls::{accessible, itself};
use super::engine::Engine;
use super::windows::class_name;
use super::{controls, uia};

/// 嵌入的元素在文字里的占位符。
const OBJECT: u16 = 0xFFFC;

/// 网页（或浏览器自己的界面）里的一处：有键盘焦点的元素，没有焦点时是整个页面。
#[derive(Clone)]
pub(super) struct Place {
    element: IAccessible,
    engine: Option<Engine>,
}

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
        Ok(Some(Self { element: current, engine: Engine::of_class(&class_name(window)) }))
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
        let _ = (is_password(&self.element), hypertext(&self.element).as_ref().and_then(selected_range));
    }

    /// 这里选中的文字，约 `max` 个字。这个元素自己没有的话，看包着它的，直到整个页面：选区可以在页面别处，而焦点留在一个输入框上。
    pub fn selection(&self, max: usize, deadline: Instant) -> Found {
        const LEVELS: usize = 16;
        let mut current = self.element.clone();
        for _ in 0..LEVELS {
            if is_password(&current) {
                return Found::Secure;
            }
            if let Some(node) = hypertext(&current)
                && let Some(range) = selected_range(&node)
            {
                // Firefox 给的文字里有那些空白。
                let looks = if self.engine == Some(Engine::Chromium) { Assembly::MOST_LOOKS } else { 0 };
                let mut found = Assembly { text: String::new(), gap: Gap::None, room: max, looks, deadline };
                found.add_selected(&current, &node, range, 0);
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
    /// 还能去认多少个文字节点。
    looks: usize,
    deadline: Instant,
}

/// 从小到大：外层隔着一行时，里面隔着的只是一格，也算一行。
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Gap {
    None,
    /// 行写满了，折到下一行。原来有没有空格，要看是什么文字。
    Wrap,
    Space,
    /// 表格的下一格。
    Cell,
    Line,
}

impl Assembly {
    /// 网页可以嵌得很深，但不会没有尽头。
    const MOST_LEVELS: usize = 100;
    /// 认一个约 0.04 毫秒。染了色的代码每个词都是一个文字节点，全选时会有几千个。
    const MOST_LOOKS: usize = 1_000;
    /// 选区从很后面开始时，不值得把前面的文字都取来认。
    const MOST_BEFORE: i32 = 10_000;

    /// `node` 是 `element` 的文字，选中的是其中的 `start` 到 `end`。
    fn add_selected(
        &mut self,
        element: &IAccessible,
        node: &IAccessibleHypertext,
        (start, end): (i32, i32),
        level: usize,
    ) {
        // 从头取起，才数得出各段是第几个孩子。
        let is_counted = self.looks > 0 && start <= Self::MOST_BEFORE;
        let from = if is_counted { 0 } else { start };
        // 一个字最多两个码元。
        let end = end.min(start.saturating_add(i32::try_from(2 * self.room).unwrap_or(i32::MAX)));
        let mut units = BSTR::new();
        // SAFETY: 输出指针有效，得到的字符串归 `units`。
        if unsafe { node.text(from, end, &mut units) }.is_err() {
            return;
        }
        // SAFETY: 只读查询。
        let count = if is_counted { unsafe { element.accChildCount() }.unwrap_or(0) } else { 0 };
        let pieces = pieces(&units, count, |child| {
            self.looks = self.looks.checked_sub(1)?;
            name(element, child)
        });
        let mut children = Children { element, last: None };
        let mut before = None;
        for piece in pieces {
            let selected = piece.start.max((start - from) as usize)..piece.end;
            let Some(run) = units.get(selected).filter(|run| !run.is_empty()) else { continue };
            if run != [OBJECT] {
                self.look_between(&mut children, before, piece.child, run);
                self.add_run(run);
            } else if self.room == 0 || Instant::now() >= self.deadline {
                return;
            } else if level < Self::MOST_LEVELS
                && let Some(embedded) = embedded(node, from.saturating_add(piece.start as i32))
            {
                let attributes = embedded.attributes();
                let gap = gap(&attributes);
                self.gap = self.gap.max(gap);
                self.look_between(&mut children, before, piece.child, run);
                // 自成一块的不是文字的一部分，折行时也与前面的分开。
                if self.gap == Gap::Wrap && attributes.contains("display:inline-") {
                    self.gap = Gap::Space;
                }
                self.add_embedded(&embedded.0, level + 1);
                self.gap = self.gap.max(gap);
            }
            before = piece.child;
        }
    }

    fn add_embedded(&mut self, element: &IAccessible, level: usize) {
        if !is_password(element)
            && let Ok(node) = element.cast::<IAccessibleHypertext>()
            && let Some(range) = selected_range(&node)
        {
            self.add_selected(element, &node, range, level);
        }
    }

    /// 相邻的两个孩子，文字直接接在一起时，看看画出来是不是分开的。`run` 是后一个的文字，或者 [`OBJECT`]。
    fn look_between(&mut self, children: &mut Children, before: Option<i32>, after: Option<i32>, run: &[u16]) {
        let first = run.first().and_then(|unit| char::from_u32(u32::from(*unit)));
        if self.gap == Gap::None
            && let Some(last) = self.text.chars().next_back()
            && !first.is_some_and(|first| is_tight(last, first))
            && let (Some(before), Some(after)) = (before, after)
            && let (Some(before), Some(after)) = (children.area(before), children.area(after))
        {
            self.gap = before.gap_to(after, || children.area(0));
        }
    }

    fn add_run(&mut self, run: &[u16]) {
        let run = uia::text(run);
        let Some(first) = run.chars().next() else { return };
        let gap = std::mem::replace(&mut self.gap, Gap::None);
        if let Some(last) = self.text.chars().next_back().filter(|last| *last != '\n') {
            match gap {
                Gap::None => {}
                Gap::Wrap if !is_spaced(last, first) => {}
                Gap::Wrap | Gap::Space if is_tight(last, first) => {}
                Gap::Wrap | Gap::Space => self.text.push(' '),
                Gap::Cell => self.text.push('\t'),
                Gap::Line => self.text.push('\n'),
            }
        }
        self.room = self.room.saturating_sub(run.chars().count());
        self.text.push_str(&run);
    }
}

/// 元素的文字里的一段：一个文字节点，或者嵌着的一个元素。
#[derive(Debug, PartialEq, Eq)]
struct Piece {
    start: usize,
    end: usize,
    /// 是第几个孩子，从 1 数起。认不出的没有。
    child: Option<i32>,
}

/// 把元素的文字按孩子分开。嵌着的元素占一个码元；文字节点有多长，要看它的名字（`name`）——名字就是它的文字。有一个对不上，
/// 后面的就都不认了，只把嵌着的元素分出来。
fn pieces(units: &[u16], count: i32, mut name: impl FnMut(i32) -> Option<BSTR>) -> Vec<Piece> {
    let mut pieces = Vec::new();
    let mut start = 0;
    // 只有一个孩子时不用认。
    let count = if count > 1 { count } else { 0 };
    for child in 1..=count {
        let rest = &units[start..];
        let length = match rest.first() {
            None => break,
            Some(&OBJECT) => 1,
            Some(_) => {
                // 最后一个可能只选中了前面一部分。
                let name = name(child).filter(|name| name.iter().zip(rest).all(|(one, other)| one == other));
                match name.map_or(0, |name| name.len().min(rest.len())) {
                    0 => break,
                    length => length,
                }
            }
        };
        pieces.push(Piece { start, end: start + length, child: Some(child) });
        start += length;
    }
    for run in units[start..].chunk_by(|one, next| *one != OBJECT && *next != OBJECT) {
        pieces.push(Piece { start, end: start + run.len(), child: None });
        start += run.len();
    }
    pieces
}

/// 一个元素的孩子画在哪里。相邻的两段都要比，每个会用到两次，所以记住上一次问的。
struct Children<'a> {
    element: &'a IAccessible,
    last: Option<(i32, Option<Area>)>,
}

impl Children<'_> {
    /// 第几个，从 1 数起；0 是元素自己。没有画出来的没有。
    fn area(&mut self, child: i32) -> Option<Area> {
        if let Some((_, area)) = self.last.filter(|(last, _)| *last == child) {
            return area;
        }
        let (mut left, mut top, mut width, mut height) = (0, 0, 0, 0);
        // SAFETY: 输出指针有效。
        let asked =
            unsafe { self.element.accLocation(&mut left, &mut top, &mut width, &mut height, &VARIANT::from(child)) };
        let [left, top, width, height] = [left, top, width, height].map(i64::from);
        let is_drawn = asked.is_ok() && width > 0 && height > 0;
        let area = is_drawn.then_some(Area { left, top, right: left + width, bottom: top + height });
        self.last = Some((child, area));
        area
    }
}

/// 画在屏幕上的哪里（物理像素）。
#[derive(Clone, Copy, Debug)]
struct Area {
    left: i64,
    top: i64,
    right: i64,
    bottom: i64,
}

impl Area {
    /// 与同一个元素里接着的那一段隔着什么。`around` 是这个元素。
    fn gap_to(self, next: Self, around: impl FnOnce() -> Option<Self>) -> Gap {
        let line = (self.bottom - self.top).min(next.bottom - next.top);
        let shared = self.bottom.min(next.bottom) - self.top.max(next.top);
        if 2 * shared >= line {
            // 在同一行，也可能从右往左写。位置是向外取整的：紧挨着的两段量出来是碰着的，隔开一个像素就是真的隔开了。
            let is_apart = next.left > self.right || next.right < self.left;
            return if is_apart { Gap::Space } else { Gap::None };
        }
        // 不在下一行的是上标、注音。
        let is_below = next.top + next.bottom >= 2 * self.bottom;
        let Some(around) = is_below.then(around).flatten() else { return Gap::None };
        // 剩下的地方明明放得下它，就不是行写满了，是另起的一行。句读不能放在行首，会带着前面的字一起折下去，所以多算两个字。
        // 左右的留白当作一样宽；太宽的不是留白，是居中。
        let blank = (next.left - around.left).min(4 * line);
        let room = around.right - blank - self.right;
        if room >= next.right - next.left + 2 * line { Gap::Line } else { Gap::Wrap }
    }
}

/// 两个字之间折了行，就说明原来有空格：用空格分词的文字，词的中间不折行。泰文与它之后的（中日韩……）大多不是。
fn is_spaced(last: char, first: char) -> bool {
    last.is_alphanumeric() && last.max(first) < '\u{e00}'
}

/// 两个字之间用不着再有空格：已经有空白，或者是贴着写的括号与句读，画得隔开一点也一样。
fn is_tight(last: char, first: char) -> bool {
    last.is_whitespace()
        || first.is_whitespace()
        || "([{“‘（［｛「『【〔《〈".contains(last)
        || ",.;:!?)]}”’…，。、；：！？）］｝」』】〕》〉".contains(first)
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

    /// 写法是 `名字:值;名字:值;`。读不到时是空的。
    fn attributes(&self) -> String {
        let mut attributes = BSTR::new();
        let object = self.0.as_raw();
        // SAFETY: 这个指针由 `of` 按 `IAccessible2` 取得，它的方法表就是 `Accessible2Methods`；输出指针有效。
        let read = unsafe {
            let methods = &**object.cast::<*const Accessible2Methods>();
            (methods.attributes)(object, &mut attributes)
        };
        if read.is_ok() { String::from_utf16_lossy(&attributes) } else { String::new() }
    }
}

/// 有这些属性的元素，与前后的文字隔着什么。`display` 是 CSS 里的那个。
fn gap(attributes: &str) -> Gap {
    match attributes.split(';').find_map(|attribute| attribute.strip_prefix("display:")) {
        Some("table-cell") => Gap::Cell,
        Some(display) if display.starts_with("inline") || display.starts_with("ruby") || display == "contents" => {
            Gap::None
        }
        _ => Gap::Line,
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

/// `element` 的第几个孩子叫什么，从 1 数起。
fn name(element: &IAccessible, child: i32) -> Option<BSTR> {
    // SAFETY: 只读查询。
    unsafe { element.get_accName(&VARIANT::from(child)) }.ok()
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
        let mut row = Assembly { text: String::new(), gap: Gap::Line, room: 6, looks: 0, deadline: far };
        // 一行里有两格，接着是下一行。
        for (gap, run) in [(Gap::Cell, "a"), (Gap::Cell, "b"), (Gap::Line, "c"), (Gap::None, "d\r\n"), (Gap::Line, "e")]
        {
            row.gap = row.gap.max(gap);
            row.add_run(&run.encode_utf16().collect::<Vec<_>>());
        }
        assert_eq!((row.text.as_str(), row.room), ("a\tb\ncd\ne", 0));
    }

    fn area(left: i64, top: i64, right: i64, bottom: i64) -> Area {
        Area { left, top, right, bottom }
    }

    /// 位置取自真实的浏览器：16 像素的字，网页宽 1153 像素。
    #[test]
    fn pieces_drawn_apart_are_separated() {
        let gap = |one: Area, next: Area| one.gap_to(next, || Some(area(76, 500, 1229, 700)));
        // 中间有一个空格：行内块后面的链接、从右往左写的、9 像素的字（空格只有两个多像素宽）。
        assert_eq!(gap(area(87, 155, 117, 172), area(120, 155, 161, 172)), Gap::Space);
        assert_eq!(gap(area(1199, 540, 1229, 559), area(1169, 540, 1196, 559)), Gap::Space);
        assert_eq!(gap(area(76, 544, 89, 555), area(90, 544, 104, 555)), Gap::Space);
        // 一行的两头。
        assert_eq!(gap(area(76, 540, 111, 558), area(341, 540, 376, 558)), Gap::Space);
        // 一个词的几段、上标、折成两行的链接后面的字、注音。
        assert_eq!(gap(area(76, 538, 92, 555), area(92, 538, 132, 556)), Gap::None);
        assert_eq!(gap(area(76, 540, 115, 558), area(114, 536, 122, 551)), Gap::None);
        assert_eq!(gap(area(76, 531, 212, 566), area(168, 549, 197, 566)), Gap::None);
        assert_eq!(gap(area(76, 540, 108, 558), area(80, 529, 104, 541)), Gap::None);
        // 一格在另一格下面，靠左与居中。
        assert_eq!(gap(area(76, 531, 100, 549), area(76, 549, 100, 567)), Gap::Line);
        assert_eq!(gap(area(580, 531, 720, 549), area(600, 549, 700, 567)), Gap::Line);
    }

    #[test]
    fn a_line_that_is_full_goes_on_in_the_next_one() {
        // 左右各留白 24 像素，一行到 300 为止。
        let gap = |end: i64, width: i64| {
            area(180, 531, end, 549).gap_to(area(100, 549, 100 + width, 567), || Some(area(76, 500, 324, 600)))
        };
        // 刚好写满；放不下接着的一个词；放得下，但后面跟着句读。
        assert_eq!(gap(296, 32), Gap::Wrap);
        assert_eq!(gap(240, 64), Gap::Wrap);
        assert_eq!(gap(268, 16), Gap::Wrap);
        assert_eq!(gap(220, 32), Gap::Line);
        assert_eq!(area(180, 531, 296, 549).gap_to(area(100, 549, 132, 567), || None), Gap::None);
    }

    #[test]
    fn text_is_divided_among_the_children() {
        let units = |text: &str| text.encode_utf16().collect::<Vec<_>>();
        let divide = |text: &str, names: &[&str]| {
            pieces(&units(text), names.len() as i32, |child| Some(BSTR::from(names[child as usize - 1])))
                .into_iter()
                .map(|piece| (String::from_utf16_lossy(&units(text)[piece.start..piece.end]), piece.child))
                .collect::<Vec<_>>()
        };
        let known = |pieces: &[(&str, i32)]| {
            pieces.iter().map(|(text, child)| (text.to_string(), Some(*child))).collect::<Vec<_>>()
        };
        assert_eq!(
            divide("a little\u{fffc}.", &["a ", "little", "longer", "."]),
            known(&[("a ", 1), ("little", 2), ("\u{fffc}", 3), (".", 4)])
        );
        // 选区停在第二个中间。
        assert_eq!(divide("onetw", &["one", "two", "three"]), known(&[("one", 1), ("tw", 2)]));
        // 名字对不上，或者没有名字。
        let unknown = |text: &str| (text.to_owned(), None);
        for name in ["two", ""] {
            assert_eq!(
                divide("onetwee\u{fffc}\u{fffc}x", &["one", name, "a", "b", "x"]),
                [known(&[("one", 1)]), ["twee", "\u{fffc}", "\u{fffc}", "x"].map(unknown).to_vec()].concat()
            );
        }
        // 只有一个孩子时不去问。
        assert_eq!(pieces(&units("one"), 1, |_| unreachable!()), [Piece { start: 0, end: 3, child: None }]);
    }

    #[test]
    fn a_space_is_added_only_between_words() {
        let join = |one: &str, gap: Gap, next: &str| {
            let deadline = Instant::now() + std::time::Duration::from_secs(60);
            let mut joined = Assembly { text: one.to_owned(), gap, room: 99, looks: 0, deadline };
            joined.add_run(&next.encode_utf16().collect::<Vec<_>>());
            joined.text
        };
        for (one, next, apart, wrapped) in [
            ("little", "longer", "little longer", "little longer"),
            ("small", "(box)", "small (box)", "small (box)"),
            ("标签", "链接", "标签 链接", "标签链接"),
            ("速度", "99", "速度 99", "速度99"),
            ("Rust", "语言", "Rust 语言", "Rust语言"),
            ("half-", "words", "half- words", "half-words"),
            ("Vec", ", Box", "Vec, Box", "Vec, Box"),
            ("使用（", "Vec", "使用（Vec", "使用（Vec"),
            ("one ", "two", "one two", "one two"),
            ("one", " two", "one two", "one two"),
            ("one\n", "two", "one\ntwo", "one\ntwo"),
            ("", "one", "one", "one"),
        ] {
            assert_eq!(join(one, Gap::Space, next), apart);
            assert_eq!(join(one, Gap::Wrap, next), wrapped);
        }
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
