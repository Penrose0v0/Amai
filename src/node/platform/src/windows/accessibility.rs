//! 控件树（UI Automation）。遍历、裁剪、上限与预算在 `amai_node_core::ax`，这里只给出一个个元素。
//!
//! - **直接对应窗口**：由窗口句柄取元素，不需要按位置与标题去猜。别的顶层窗口（对话框、弹出菜单）会出现在它的树里，
//!   跳过：它们自己就在窗口清单里。
//! - **密码框**：是不是密码框与位置、角色一起取；值与正文只在知道它不是密码框之后才单独去取。
//! - **只看看得见的**：看不见的元素不去要孩子；很长的列表从屏幕上的那几行开始，不逐行枚举。
//! - **读不到就说读不到**：权限更高的窗口、还没有准备好的网页返回错误，不返回一棵看上去"没有密码框"的树。
//! - 会改变 Chromium 应用的状态，规则见 [`super::engine`]。
#![allow(non_upper_case_globals, reason = "系统常量用在匹配里")]

use std::cell::{Cell, OnceCell};
use std::collections::VecDeque;
use std::ops::Range;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::AtomicUsize;
use std::time::{Duration, Instant};

use amai_node_core::ax::{self, AxContent, AxFetch, AxStructure, AxTreeSource};
use amai_node_core::capture::{AxCapture, AxUnavailable, EditableRole};
use amai_node_core::geometry::{Point, Rect};
use amai_node_core::platform::{AccessibilityReader, AxReadLimits, AxTarget};
use windows::Win32::Foundation::{HWND, LPARAM, POINT, RECT, WPARAM};
use windows::Win32::UI::Accessibility::*;
use windows::Win32::UI::Controls::{EM_CHARFROMPOS, EM_GETFIRSTVISIBLELINE, EM_LINEINDEX};
use windows::Win32::UI::WindowsAndMessaging::{
    CBS_DROPDOWN, CBS_DROPDOWNLIST, CBS_SIMPLE, ES_MULTILINE, GA_ROOT, GWL_STYLE, GetAncestor, GetClientRect,
    GetWindowLongPtrW, IsHungAppWindow, IsWindowUnicode, OBJID_CLIENT, SMTO_ABORTIFHUNG, SendMessageTimeoutW,
    WindowFromPoint,
};
use windows::core::Interface;

use super::engine::{Engine, OPENED, chromium_process};
use super::process;
use super::uia::{
    CallError, Client, ClientThread, Element, Failure, Fetched, MESSAGE_TIMEOUT, Request, TextView, View, cached_flag,
    cached_text, children, normalized, refreshed,
};
use super::windows::{class_name, creator_of, is_window, rect, window_handle, window_process};

/// 网页的控件树是异步送到的，第一次去问之后的这段时间里值得等一等。
const WEB_WARM_UP: Duration = Duration::from_secs(5);
const WEB_POLL: Duration = Duration::from_millis(20);

/// 用 UI Automation 读窗口的控件树。
pub struct SystemAccessibilityReader {
    thread: ClientThread,
}

impl Default for SystemAccessibilityReader {
    fn default() -> Self {
        Self { thread: ClientThread::new("amai-tree", Arc::new(AtomicUsize::new(0))) }
    }
}

impl AccessibilityReader for SystemAccessibilityReader {
    /// 最长约 `limits.time_limit` 加两次往返的时限。
    fn read(&self, target: &AxTarget, limits: &AxReadLimits) -> AxCapture {
        let window = window_handle(target.window_id);
        // 窗口编号会被重用。
        if !is_window(window) || (window_process(window) != target.pid && creator_of(window) != target.pid) {
            return Err(AxUnavailable::WindowNotFound);
        }
        if process::is_more_privileged(target.pid) || is_fragile(target.pid) {
            return Err(AxUnavailable::WindowNotFound);
        }
        // SAFETY: 句柄可以无效。
        if unsafe { IsHungAppWindow(window) }.as_bool() {
            return Err(AxUnavailable::Unresponsive);
        }
        let (target, limits) = (target.clone(), *limits);
        let longest = limits.time_limit + 2 * MESSAGE_TIMEOUT;
        self.thread.call(longest, move |client| read_window(client, &target, &limits)).unwrap_or_else(|error| {
            Err(match error {
                CallError::TimedOut => AxUnavailable::TimedOut,
                CallError::Unavailable => AxUnavailable::NotTrusted,
            })
        })
    }
}

/// 有用户报告说，外部程序读它的控件树会让它崩溃（经典版 Outlook 的"已发送邮件"）。没有条件验证，宁可只用文字识别。
/// 新版 Outlook（`olk.exe`）是网页应用，不在此列。
fn is_fragile(pid: u32) -> bool {
    process::executable(pid)
        .is_some_and(|path| path.file_name().is_some_and(|name| name.eq_ignore_ascii_case("outlook.exe")))
}

fn read_window(client: &Client, target: &AxTarget, limits: &AxReadLimits) -> AxCapture {
    let window = window_handle(target.window_id);
    let started = Instant::now();
    let web = match chromium_process(window) {
        None => None,
        Some(pid) => Some(OPENED.enter(window, pid).ok_or(AxUnavailable::WindowNotFound)?),
    };
    let requests = Requests::new(client).map_err(|_| AxUnavailable::NotTrusted)?;
    loop {
        let tree = Tree {
            client,
            requests: &requests,
            window,
            deadline: Instant::now() + limits.time_limit,
            max_text: i32::try_from(limits.max_text_length).unwrap_or(i32::MAX).saturating_add(1),
            is_page_pending: Cell::new(false),
        };
        let capture = ax::read_tree(&tree, target, limits);
        if !tree.is_page_pending.get() {
            return capture;
        }
        // 网页的内容与里面的密码框还读不到，已经读到的不能当作这个窗口的全部。
        let is_worth_waiting = web.is_some_and(|since| since.elapsed() < WEB_WARM_UP);
        if !is_worth_waiting || started.elapsed() + WEB_POLL >= limits.time_limit {
            return Err(AxUnavailable::WindowNotFound);
        }
        std::thread::sleep(WEB_POLL);
    }
}

// MARK: 一次往返取什么

/// 不含内容的属性。`Name` 是标签：屏幕上的字，或给读屏软件的说明。
const STRUCTURE: [UIA_PROPERTY_ID; 7] = [
    UIA_ControlTypePropertyId,
    UIA_BoundingRectanglePropertyId,
    UIA_IsPasswordPropertyId,
    UIA_IsOffscreenPropertyId,
    UIA_HasKeyboardFocusPropertyId,
    UIA_NativeWindowHandlePropertyId,
    UIA_NamePropertyId,
];
/// 网页里还要 ARIA 角色，见 [`Facts::is_plain_text`]。
const WEB_STRUCTURE: [UIA_PROPERTY_ID; 8] = [
    UIA_ControlTypePropertyId,
    UIA_BoundingRectanglePropertyId,
    UIA_IsPasswordPropertyId,
    UIA_IsOffscreenPropertyId,
    UIA_HasKeyboardFocusPropertyId,
    UIA_NativeWindowHandlePropertyId,
    UIA_NamePropertyId,
    UIA_AriaRolePropertyId,
];
const ACCESS: [UIA_PROPERTY_ID; 2] = [UIA_IsValuePatternAvailablePropertyId, UIA_ValueIsReadOnlyPropertyId];
const VALUE: [UIA_PROPERTY_ID; 3] =
    [UIA_IsValuePatternAvailablePropertyId, UIA_ValueIsReadOnlyPropertyId, UIA_ValueValuePropertyId];
const WEB_VALUE: [UIA_PROPERTY_ID; 4] =
    [UIA_ValueIsReadOnlyPropertyId, UIA_ValueValuePropertyId, UIA_AriaRolePropertyId, UIA_AriaPropertiesPropertyId];

struct Requests {
    window: Request,
    children: Request,
    web_children: Request,
    /// 能不能改写，不含文字。
    access: Request,
    value: Request,
    cells: Request,
    web_value: Request,
    framework: Request,
    class: Request,
    rows: Request,
}

impl Requests {
    fn new(client: &Client) -> Fetched<Self> {
        let element = |properties: &[UIA_PROPERTY_ID]| client.element_request(View::Raw, properties);
        Ok(Self {
            window: element(&WEB_STRUCTURE)?,
            children: client.children_request(View::Control, &STRUCTURE)?,
            // 控件视图会去掉网页里分节的容器，几千个元素就挤在一层里，没有办法整段跳过看不见的。
            web_children: client.children_request(View::Raw, &WEB_STRUCTURE)?,
            access: element(&ACCESS)?,
            value: element(&VALUE)?,
            cells: client.children_request(View::Control, &VALUE)?,
            web_value: element(&WEB_VALUE)?,
            framework: element(&[UIA_FrameworkIdPropertyId])?,
            class: element(&[UIA_ClassNamePropertyId])?,
            rows: element(&[UIA_GridRowCountPropertyId])?,
        })
    }
}

// MARK: 元素

/// 树里的一个元素。
struct Node {
    element: Element,
    facts: Facts,
    around: Rc<Around>,
    /// 同一个元素，值与能不能改写已经随整行一起取好，见 [`Tree::cells`]。
    valued: Option<Element>,
    /// 读结构时定下来，读文字时用。
    reading: OnceCell<Reading>,
}

/// 同一个父元素的孩子共有的情况。
struct Around {
    /// 窗口自己是 0。
    depth: u32,
    engine: Engine,
    /// 能露出来的范围：窗口的可见区域，再被祖先里会裁剪的元素逐层裁小。
    clip: Vec<Rect>,
    /// 父元素是浏览器放页面的那个窗口。
    is_page_host: bool,
    /// 父元素是列表或表格里的一行。
    is_row: bool,
}

impl Node {
    fn new(element: Element, facts: Facts, around: Rc<Around>) -> Self {
        Self { element, facts, around, valued: None, reading: OnceCell::new() }
    }

    /// 表格里的单元格。
    fn is_cell(&self) -> bool {
        match self.facts.kind {
            UIA_DataItemControlTypeId => true,
            UIA_EditControlTypeId => self.around.is_row,
            _ => false,
        }
    }

    /// 单元格的字在值里，名字是列标题、行号一类，屏幕上这个位置没有。
    fn cell(&self) -> Option<&Element> {
        self.valued.as_ref().filter(|element| cached_flag(element, UIA_IsValuePatternAvailablePropertyId))
    }

    /// 已经在手上的、这个元素会显示的字。
    fn known_text(&self) -> Option<String> {
        match self.cell() {
            Some(cell) => cached_text(cell, UIA_ValueValuePropertyId),
            None => self.facts.name.clone(),
        }
    }
}

/// 随父元素的孩子一起取好的属性，读它们不再有往返。
struct Facts {
    kind: UIA_CONTROLTYPE_ID,
    /// 没有面积时为 `None`。
    frame: Option<Rect>,
    is_password: bool,
    /// 应用说它不在屏幕上：滚出去了，或者没有显示。
    is_offscreen: bool,
    is_focused: bool,
    /// 元素自己有一个窗口。
    window: Option<HWND>,
    /// 密码框的不取出来。
    name: Option<String>,
    /// 网页里的一段纯文字，没有孩子。标题、强调也报告成"文字"，里面却可以有别的东西，包括输入框。
    is_plain_text: bool,
}

impl Facts {
    fn of(element: &Element) -> Self {
        // SAFETY: 读取的是随元素一起取回的缓存；请求里没有的属性返回错误。
        unsafe {
            let is = |value: windows::core::Result<windows::core::BOOL>| value.is_ok_and(|value| value.as_bool());
            // 每个请求里都有这一项。万一读不到，按密码框处理。
            let is_password = element.CachedIsPassword().map_or(true, |value| value.as_bool());
            Self {
                kind: element.CachedControlType().unwrap_or_default(),
                frame: element.CachedBoundingRectangle().ok().map(rect).filter(|frame| !frame.is_empty()),
                is_password,
                is_offscreen: is(element.CachedIsOffscreen()),
                is_focused: is(element.CachedHasKeyboardFocus()),
                window: element.CachedNativeWindowHandle().ok().filter(|window| !window.is_invalid()),
                name: if is_password { None } else { cached_text(element, UIA_NamePropertyId) },
                is_plain_text: cached_text(element, UIA_AriaRolePropertyId).as_deref() == Some("description"),
            }
        }
    }
}

/// 从一个元素读到的，除了结构以外的东西。密码框没有。
struct Reading {
    shape: Shape,
    /// 值或正文。
    text: Option<String>,
}

/// 文字在哪里，要不要往里看。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Shape {
    /// 名字就是上面的字，或者只是个容器。
    Labelled,
    /// 一段文字。
    Text,
    Image,
    /// 有值的控件：输入框、组合框、微调框。
    Field,
    /// 多行文字，只取看得见的那一段：原生的文档、多行输入框、终端。
    Document,
    /// 滚动条、分隔线一类，没有文字。
    Silent,
}

struct Tree<'a> {
    client: &'a Client,
    requests: &'a Requests,
    window: HWND,
    deadline: Instant,
    /// 一段文字最多取这么长。比上限多一个字，好让核心知道它被截断了。
    max_text: i32,
    /// 遇到了还没有送到的页面。
    is_page_pending: Cell<bool>,
}

fn fetch<T>(result: Fetched<T>) -> AxFetch<T> {
    match result {
        Ok(value) => AxFetch::Value(value),
        Err(Failure::Unresponsive) => AxFetch::Unresponsive,
        Err(Failure::Gone) => AxFetch::Failed,
    }
}

impl AxTreeSource for Tree<'_> {
    type Element = Node;

    /// Windows 没有对应的授权。
    fn is_trusted(&self) -> bool {
        true
    }

    fn window(&self, target: &AxTarget) -> AxFetch<Option<Node>> {
        let around = Around {
            depth: 0,
            engine: Engine::Native,
            clip: target.visible_region.clone(),
            is_page_host: false,
            is_row: false,
        };
        let window = self.client.window(self.window, &self.requests.window);
        fetch(window.map(|element| Some(Node::new(element.clone(), Facts::of(&element), Rc::new(around)))))
    }

    fn structure(&self, node: &Node) -> AxFetch<AxStructure<Node>> {
        fetch(self.describe(node))
    }

    fn content(&self, node: &Node, structure: &AxStructure<Node>) -> AxFetch<AxContent> {
        AxFetch::Value(self.texts(node, &structure.children))
    }
}

impl Tree<'_> {
    fn describe(&self, node: &Node) -> Fetched<AxStructure<Node>> {
        let facts = &node.facts;
        let mut structure = AxStructure {
            platform_role: role(facts.kind).to_owned(),
            editable: None,
            is_secure: facts.is_password,
            clips_children: false,
            frame: facts.frame,
            children: Vec::new(),
            visible_rows: None,
            is_focused: facts.is_focused,
        };
        if facts.is_password {
            // 没有位置、应用又说它没有显示：画面上没有它，不算"不知道在哪里"。
            structure.is_secure = !(facts.is_offscreen && facts.frame.is_none());
            return Ok(structure);
        }
        if node.around.depth > 0 && !self.is_visible(node) {
            // 不再往里看。展开的树节点例外：它自己滚出去了，下面的子节点还可能在屏幕上。
            structure.frame = None;
            if facts.kind != UIA_TreeItemControlTypeId {
                return Ok(structure);
            }
        }

        let engine = self.engine(node)?;
        let (shape, editable, text) = self.read(node, engine)?;
        structure.editable = editable;
        structure.clips_children = facts.window.is_some()
            || matches!(
                facts.kind,
                UIA_DocumentControlTypeId
                    | UIA_ListControlTypeId
                    | UIA_TreeControlTypeId
                    | UIA_DataGridControlTypeId
                    | UIA_TableControlTypeId
            );
        let is_leaf = is_leaf(facts, engine, shape, text.is_some());
        let _ = node.reading.set(Reading { shape, text });
        if is_leaf {
            return Ok(structure);
        }

        let clip = match facts.frame {
            Some(frame) if structure.clips_children => {
                node.around.clip.iter().filter_map(|part| part.intersection(&frame)).collect()
            }
            _ => node.around.clip.clone(),
        };
        let is_page_host = engine == Engine::Chromium && facts.window.is_some();
        let is_row = matches!(facts.kind, UIA_ListItemControlTypeId | UIA_DataItemControlTypeId);
        let around = Rc::new(Around { depth: node.around.depth + 1, engine, clip, is_page_host, is_row });
        if let Some(rows) = self.rows_on_screen(node, &around)? {
            structure.visible_rows = Some(rows);
            return Ok(structure);
        }
        let request = if engine.is_web() { &self.requests.web_children } else { &self.requests.children };
        let elements = children(&node.element, request)?;
        structure.children = elements.into_iter().filter_map(|child| self.child(child, &around)).collect();
        self.cells(node, &mut structure.children)?;
        if is_pending_page(node, engine) && structure.children.is_empty() {
            self.is_page_pending.set(true);
        }
        Ok(structure)
    }

    /// 应用没有说它在屏幕外，位置也与看得见的范围相交。没有位置的（只起分组作用的容器）要看过孩子才知道。
    fn is_visible(&self, node: &Node) -> bool {
        match node.facts.frame {
            Some(frame) => !node.facts.is_offscreen && node.around.clip.iter().any(|part| part.intersects(&frame)),
            None => !(node.facts.is_offscreen && is_item(node.facts.kind)),
        }
    }

    fn child(&self, element: Element, around: &Rc<Around>) -> Option<Node> {
        let facts = Facts::of(&element);
        // 系统标题栏：标题已经在窗口上了，其余是最小化、最大化、关闭按钮。
        if around.depth == 1 && facts.kind == UIA_TitleBarControlTypeId {
            return None;
        }
        // SAFETY: 句柄可以无效。
        let is_ours = facts.window.is_none_or(|window| unsafe { GetAncestor(window, GA_ROOT) } == self.window);
        is_ours.then(|| Node::new(element, facts, around.clone()))
    }

    /// 一行里的各个单元格，值一次取齐。已经知道里面没有密码框才取。
    fn cells(&self, row: &Node, children: &mut [Node]) -> Fetched<()> {
        let is_worthwhile = children.iter().filter(|child| child.is_cell()).count() > 1;
        if !is_worthwhile || children.iter().any(|child| child.facts.is_password || child.around.engine.is_web()) {
            return Ok(());
        }
        let mut valued = self::children(&row.element, &self.requests.cells)?.into_iter();
        for cell in children.iter_mut().filter(|child| child.is_cell()) {
            // 两次之间这一行可能变了：对不上的之后单独取。
            cell.valued = valued.find(|element| self.client.is_same(element, &cell.element));
        }
        Ok(())
    }

    /// 从这个元素往里是什么引擎。
    fn engine(&self, node: &Node) -> Fetched<Engine> {
        if let Some(engine) = node.facts.window.and_then(|window| Engine::of_class(&class_name(window))) {
            return Ok(engine);
        }
        // 没有自己的窗口、嵌在原生界面里的网页。
        if node.around.engine == Engine::Native && node.facts.kind == UIA_DocumentControlTypeId {
            let element = refreshed(&node.element, &self.requests.framework)?;
            let framework = cached_text(&element, UIA_FrameworkIdPropertyId);
            return Ok(framework.and_then(|framework| Engine::of_framework(&framework)).unwrap_or(Engine::Native));
        }
        Ok(node.around.engine)
    }

    // MARK: 文字

    /// 元素的文字在哪里、能不能由键盘改写，以及它的值。调用之前已经知道它不是密码框。
    fn read(&self, node: &Node, engine: Engine) -> Fetched<(Shape, Option<EditableRole>, Option<String>)> {
        let facts = &node.facts;
        match facts.kind {
            UIA_EditControlTypeId | UIA_ComboBoxControlTypeId | UIA_SpinnerControlTypeId if engine.is_web() => {
                self.read_web_field(node)
            }
            UIA_EditControlTypeId if is_multiline(facts) => self.read_document(node),
            UIA_EditControlTypeId | UIA_ComboBoxControlTypeId | UIA_SpinnerControlTypeId => self.read_field(node),
            UIA_DataItemControlTypeId if node.cell().is_some() => self.read_field(node),
            UIA_DocumentControlTypeId if !engine.is_web() => self.read_document(node),
            UIA_TextControlTypeId if !engine.is_web() && self.is_terminal(node)? => self.read_document(node),
            UIA_TextControlTypeId => Ok((Shape::Text, None, None)),
            UIA_ImageControlTypeId => Ok((Shape::Image, None, None)),
            UIA_ScrollBarControlTypeId
            | UIA_ThumbControlTypeId
            | UIA_SeparatorControlTypeId
            | UIA_ProgressBarControlTypeId
            | UIA_SliderControlTypeId => Ok((Shape::Silent, None, None)),
            // 只用来排版的面板，名字是写给开发者的窗口文字，屏幕上没有。
            UIA_PaneControlTypeId if facts.window.is_some() && node.around.depth > 0 => Ok((Shape::Silent, None, None)),
            _ => Ok((Shape::Labelled, None, None)),
        }
    }

    fn read_field(&self, node: &Node) -> Fetched<(Shape, Option<EditableRole>, Option<String>)> {
        let element = match &node.valued {
            Some(element) => element.clone(),
            None => refreshed(&node.element, &self.requests.value)?,
        };
        let is_writable = cached_flag(&element, UIA_IsValuePatternAvailablePropertyId)
            && !cached_flag(&element, UIA_ValueIsReadOnlyPropertyId);
        let editable = match node.facts.kind {
            UIA_EditControlTypeId => Some(EditableRole::TextField),
            // 只能从列表里选的组合框也说自己的值可以改。
            UIA_ComboBoxControlTypeId if !node.facts.window.is_some_and(is_drop_down_list) => {
                Some(EditableRole::ComboBox)
            }
            _ => None,
        };
        let text = cached_text(&element, UIA_ValueValuePropertyId);
        Ok((Shape::Field, editable.filter(|_| is_writable), text))
    }

    fn read_web_field(&self, node: &Node) -> Fetched<(Shape, Option<EditableRole>, Option<String>)> {
        let element = refreshed(&node.element, &self.requests.web_value)?;
        let is_search = cached_text(&element, UIA_AriaRolePropertyId).as_deref() == Some("searchbox");
        let properties = cached_text(&element, UIA_AriaPropertiesPropertyId).unwrap_or_default();
        let editable = match node.facts.kind {
            UIA_ComboBoxControlTypeId => Some(EditableRole::ComboBox),
            UIA_SpinnerControlTypeId => None,
            _ if is_search => Some(EditableRole::SearchField),
            _ if properties.split(';').any(|property| property == "multiline=true") => Some(EditableRole::TextArea),
            _ => Some(EditableRole::TextField),
        };
        let is_writable = !cached_flag(&element, UIA_ValueIsReadOnlyPropertyId);
        let text = cached_text(&element, UIA_ValueValuePropertyId);
        Ok((Shape::Field, editable.filter(|_| is_writable), text))
    }

    fn read_document(&self, node: &Node) -> Fetched<(Shape, Option<EditableRole>, Option<String>)> {
        let element = refreshed(&node.element, &self.requests.access)?;
        let has_value = cached_flag(&element, UIA_IsValuePatternAvailablePropertyId);
        let view = TextView::of(&node.element)?;
        let is_terminal = node.facts.kind == UIA_TextControlTypeId || class_name(self.window) == "ConsoleWindowClass";
        let is_writable = match &view {
            _ if has_value => !cached_flag(&element, UIA_ValueIsReadOnlyPropertyId),
            // 终端说自己是只读的，但可以往里输入。
            _ if is_terminal => true,
            Some(view) => view.is_read_only()? == Some(false),
            None => false,
        };
        let mut text = match view {
            Some(view) => view.visible(self.max_text)?,
            None => None,
        };
        if text.is_none() && has_value {
            // 不支持文字模式，只有全文。
            let whole = cached_text(&refreshed(&node.element, &self.requests.value)?, UIA_ValueValuePropertyId);
            let visible = node.facts.window.and_then(visible_characters).unwrap_or(0..usize::MAX);
            text = whole.map(|whole| normalized(&slice(&whole, visible)));
        }
        Ok((Shape::Document, is_writable.then_some(EditableRole::TextArea), text))
    }

    /// Windows Terminal 把整个终端报告成一个"文字"元素，内容要按文字模式取。
    fn is_terminal(&self, node: &Node) -> Fetched<bool> {
        const MINIMUM_HEIGHT: f64 = 100.0;
        if node.facts.frame.is_none_or(|frame| frame.height < MINIMUM_HEIGHT) {
            return Ok(false);
        }
        let element = refreshed(&node.element, &self.requests.class)?;
        Ok(cached_text(&element, UIA_ClassNamePropertyId).as_deref() == Some("TermControl"))
    }

    fn texts(&self, node: &Node, children: &[Node]) -> AxContent {
        // 遍历不会为密码框调用这里；密码框也没有 `reading`。
        let Some(reading) = node.reading.get() else { return AxContent::default() };
        let name = || node.facts.name.clone();
        match reading.shape {
            Shape::Silent => AxContent::default(),
            Shape::Image => AxContent { description: name(), ..AxContent::default() },
            Shape::Field | Shape::Document => AxContent {
                title: name().filter(|_| node.cell().is_none()),
                value: reading.text.clone(),
                description: None,
            },
            // 同一段字在孩子里还会出现一次。
            Shape::Labelled | Shape::Text if is_covered(node.facts.name.as_deref(), children) => AxContent::default(),
            Shape::Text => {
                AxContent { value: name().filter(|text| !is_mostly_hidden(node, text)), ..AxContent::default() }
            }
            Shape::Labelled => AxContent { title: name(), ..AxContent::default() },
        }
    }

    // MARK: 长列表

    /// 行数很多的列表里，屏幕上的那几行。不是这样的列表时为 `None`。
    ///
    /// 原生列表报告全部的行：几千行要取几秒，而且都花在目标应用的界面线程上。
    fn rows_on_screen(&self, node: &Node, around: &Rc<Around>) -> Fetched<Option<Vec<Node>>> {
        const LARGE_LIST: i32 = 200;
        if around.engine.is_web() || self.row_count(node)? <= LARGE_LIST {
            return Ok(None);
        }
        let is_list_box = node.facts.window.is_some_and(|window| is_standard(window, "ListBox"));
        let rows = if is_list_box { self.rows_by_position(node, around)? } else { self.rows_in_order(node, around)? };
        Ok(Some(rows.into_iter().filter_map(|element| self.child(element, around)).collect()))
    }

    fn row_count(&self, node: &Node) -> Fetched<i32> {
        if !matches!(node.facts.kind, UIA_ListControlTypeId | UIA_DataGridControlTypeId | UIA_TableControlTypeId) {
            return Ok(0);
        }
        // 有自己窗口的都答得上来有几个孩子；网格模式不是每一种都支持。
        if let Some(count) = node.facts.window.and_then(child_count) {
            return Ok(count);
        }
        let element = refreshed(&node.element, &self.requests.rows)?;
        // SAFETY: 刚按 `rows` 取过；不支持网格的元素给出缺省值 0。
        let count = unsafe { element.GetCachedPropertyValue(UIA_GridRowCountPropertyId) }?;
        Ok(i32::try_from(&count).unwrap_or(0))
    }

    /// 屏幕上这一点所在的、`list` 的直接孩子。
    fn row_at(&self, point: Point, list: &Node) -> Fetched<Option<Element>> {
        const LEVELS: usize = 6;
        if root_at(point) != self.window {
            // 清单读到之后有别的窗口盖了上来，不去读它的。
            return Ok(None);
        }
        let walker = self.client.walker(View::Control)?;
        let Ok(mut current) = self.client.at(point, &self.requests.window) else { return Ok(None) };
        for _ in 0..LEVELS {
            // SAFETY: 元素与请求都在当前线程上。
            let Ok(parent) = (unsafe { walker.GetParentElementBuildCache(&current, &self.requests.window) }) else {
                return Ok(None);
            };
            if self.client.is_same(&parent, &list.element) {
                return Ok(Some(current));
            }
            current = parent;
        }
        Ok(None)
    }

    fn is_out_of_time(&self) -> bool {
        Instant::now() >= self.deadline
    }

    /// 先在中间找到一行，再往两边走，直到走出看得见的范围。
    fn rows_in_order(&self, list: &Node, around: &Around) -> Fetched<Vec<Element>> {
        let area = around.clip.iter().max_by(|a, b| (a.width * a.height).total_cmp(&(b.width * b.height)));
        let Some(area) = area else { return Ok(Vec::new()) };
        // 有的位置上是列标题或空白。
        let mut row = None;
        for fraction in [0.5, 0.3, 0.7, 0.15, 0.9] {
            row = self.row_at(Point::new(left_inside(area), area.y + area.height * fraction), list)?;
            if row.is_some() {
                break;
            }
        }
        let Some(row) = row else { return Ok(Vec::new()) };
        let walker = self.client.walker(View::Control)?;
        let request = &self.requests.window;
        let mut rows = VecDeque::from([row.clone()]);
        for is_backward in [true, false] {
            let mut current = row.clone();
            while rows.len() < MOST_ROWS && !self.is_out_of_time() {
                // SAFETY: 元素与请求都在当前线程上。
                let next = unsafe {
                    if is_backward {
                        walker.GetPreviousSiblingElementBuildCache(&current, request)
                    } else {
                        walker.GetNextSiblingElementBuildCache(&current, request)
                    }
                };
                let Ok(next) = next else { break };
                let facts = Facts::of(&next);
                let is_visible = !facts.is_offscreen
                    && facts.frame.is_some_and(|frame| around.clip.iter().any(|part| part.intersects(&frame)));
                if !is_visible {
                    break;
                }
                if is_backward {
                    rows.push_front(next.clone())
                } else {
                    rows.push_back(next.clone())
                }
                current = next;
            }
        }
        Ok(rows.into())
    }

    /// 从上到下一处一处问过去。标准列表框走到相邻的一行要从头数起，几千行时一步就是几十毫秒。
    fn rows_by_position(&self, list: &Node, around: &Around) -> Fetched<Vec<Element>> {
        const STEP: f64 = 16.0;
        let mut rows = Vec::<Element>::new();
        for area in &around.clip {
            let mut y = area.y + 1.0;
            while y < area.max_y() && rows.len() < MOST_ROWS && !self.is_out_of_time() {
                let Some(row) = self.row_at(Point::new(left_inside(area), y), list)? else {
                    y += STEP;
                    continue;
                };
                y = Facts::of(&row).frame.map_or(y + STEP, |frame| frame.max_y().max(y) + 1.0);
                if !rows.iter().any(|known| self.client.is_same(known, &row)) {
                    rows.push(row);
                }
            }
        }
        Ok(rows)
    }
}

/// 再高的窗口也显示不下更多行。
const MOST_ROWS: usize = 300;

/// 靠近左边、又在里面的横坐标：行可以比列表窄。
fn left_inside(area: &Rect) -> f64 {
    area.x + (area.width / 2.0).min(16.0)
}

/// 没有孩子，或者里面的字已经读到了，不必往里看。
fn is_leaf(facts: &Facts, engine: Engine, shape: Shape, has_text: bool) -> bool {
    match shape {
        Shape::Image => true,
        // 没有按文字模式取到正文的，正文在孩子里。
        Shape::Document => has_text,
        // 排版用的面板还是要往里看。
        Shape::Silent => facts.kind != UIA_PaneControlTypeId,
        Shape::Text => !engine.is_web() || facts.is_plain_text,
        // 原生的组合框即使收着也列出全部选项。网页里自己拼的输入框没有值，字在孩子里。
        Shape::Field => has_text || facts.kind == UIA_EditControlTypeId && !engine.is_web(),
        Shape::Labelled => {
            facts.name.is_some()
                && engine != Engine::Gecko
                && matches!(
                    facts.kind,
                    UIA_ButtonControlTypeId
                        | UIA_CheckBoxControlTypeId
                        | UIA_RadioButtonControlTypeId
                        | UIA_HyperlinkControlTypeId
                )
        }
    }
}

/// 整个页面的文档还没有位置：它的控件树还在路上。
fn is_pending_page(node: &Node, engine: Engine) -> bool {
    engine == Engine::Chromium
        && node.facts.kind == UIA_DocumentControlTypeId
        && node.facts.frame.is_none()
        && (node.around.is_page_host || node.around.engine == Engine::Native)
}

/// 列表里的一项或一个控件，不是容器：说自己不在屏幕上，里面就没有看得见的。
fn is_item(kind: UIA_CONTROLTYPE_ID) -> bool {
    matches!(
        kind,
        UIA_ListItemControlTypeId
            | UIA_DataItemControlTypeId
            | UIA_TextControlTypeId
            | UIA_EditControlTypeId
            | UIA_ComboBoxControlTypeId
            | UIA_ImageControlTypeId
            | UIA_ButtonControlTypeId
            | UIA_MenuItemControlTypeId
            | UIA_ScrollBarControlTypeId
    )
}

/// 可能有很多行的输入框。
fn is_multiline(facts: &Facts) -> bool {
    /// 单行输入框连同边距也不到这么高（像素）。
    const TALLER_THAN_ONE_LINE: f64 = 64.0;
    if let Some(window) = facts.window.filter(|window| is_standard(*window, "Edit")) {
        return style(window) & ES_MULTILINE != 0;
    }
    facts.frame.is_some_and(|frame| frame.height > TALLER_THAN_ONE_LINE)
}

/// 名字里的字在孩子的名字里都有：列表项、标题、单元格的名字由内容拼成，两份都留下就重复了。
fn is_covered(name: Option<&str>, children: &[Node]) -> bool {
    let Some(name) = name else { return true };
    let texts: Vec<_> = children.iter().filter_map(Node::known_text).collect();
    covers(texts.iter().map(String::as_str), name)
}

/// 依次取走各段之后，`whole` 里不剩字母与数字。
fn covers<'a>(parts: impl Iterator<Item = &'a str>, whole: &str) -> bool {
    let mut rest = whole;
    for part in parts.map(str::trim).filter(|part| !part.is_empty()) {
        if let Some(at) = rest.find(part) {
            if rest[..at].chars().any(char::is_alphanumeric) {
                return false;
            }
            rest = &rest[at + part.len()..];
        }
    }
    !rest.chars().any(char::is_alphanumeric)
}

/// 一大段文字只露出一小部分，又不知道是哪一部分：留下来会远远超出用户看到的。
fn is_mostly_hidden(node: &Node, text: &str) -> bool {
    const LONG_TEXT: usize = 2000;
    const MINIMUM_VISIBLE: f64 = 0.5;
    let Some(frame) = node.facts.frame.filter(|_| text.len() > LONG_TEXT) else { return false };
    let visible = node.around.clip.iter().filter_map(|part| part.intersection(&frame));
    visible.map(|part| part.width * part.height).sum::<f64>() < MINIMUM_VISIBLE * frame.width * frame.height
}

/// 屏幕上这一点最前面的顶层窗口。
fn root_at(point: Point) -> HWND {
    let point = POINT { x: point.x.round() as i32, y: point.y.round() as i32 };
    // SAFETY: 没有前提；那里没有窗口时返回空句柄。
    unsafe { GetAncestor(WindowFromPoint(point), GA_ROOT) }
}

// MARK: 标准控件

/// 窗口是某一种标准控件。WinForms 的类名把原来的名字夹在中间：`WindowsForms10.EDIT.app.0.34f5582_r6_ad1`。
fn is_standard(window: HWND, class: &str) -> bool {
    class_name(window).split('.').any(|part| part.eq_ignore_ascii_case(class))
}

fn style(window: HWND) -> i32 {
    // SAFETY: 只读查询，句柄无效时返回 0。
    unsafe { GetWindowLongPtrW(window, GWL_STYLE) as i32 }
}

fn is_drop_down_list(window: HWND) -> bool {
    const KIND: i32 = CBS_SIMPLE | CBS_DROPDOWN | CBS_DROPDOWNLIST;
    is_standard(window, "ComboBox") && style(window) & KIND == CBS_DROPDOWNLIST
}

/// 控件有几个孩子。
fn child_count(window: HWND) -> Option<i32> {
    let mut object = std::ptr::null_mut();
    // SAFETY: 输出指针有效；成功时得到的引用归 `IAccessible`，离开时释放。
    unsafe {
        AccessibleObjectFromWindow(window, OBJID_CLIENT.0 as u32, &IAccessible::IID, &mut object).ok()?;
        (!object.is_null()).then(|| IAccessible::from_raw(object))?.accChildCount().ok()
    }
}

/// 多行输入框里看得见的那些行，在全文里的位置（UTF-16 码元）。
fn visible_characters(window: HWND) -> Option<Range<usize>> {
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

/// 按 UTF-16 码元取一段，超出的部分不算。
fn slice(text: &str, range: Range<usize>) -> String {
    let units: Vec<u16> = text.encode_utf16().skip(range.start).take(range.end.saturating_sub(range.start)).collect();
    String::from_utf16_lossy(&units)
}

/// 角色的稳定名字。系统另有一个按界面语言翻译过的，不能用。
fn role(kind: UIA_CONTROLTYPE_ID) -> &'static str {
    match kind {
        UIA_AppBarControlTypeId => "UIA.AppBar",
        UIA_ButtonControlTypeId => "UIA.Button",
        UIA_CalendarControlTypeId => "UIA.Calendar",
        UIA_CheckBoxControlTypeId => "UIA.CheckBox",
        UIA_ComboBoxControlTypeId => "UIA.ComboBox",
        UIA_CustomControlTypeId => "UIA.Custom",
        UIA_DataGridControlTypeId => "UIA.DataGrid",
        UIA_DataItemControlTypeId => "UIA.DataItem",
        UIA_DocumentControlTypeId => "UIA.Document",
        UIA_EditControlTypeId => "UIA.Edit",
        UIA_GroupControlTypeId => "UIA.Group",
        UIA_HeaderControlTypeId => "UIA.Header",
        UIA_HeaderItemControlTypeId => "UIA.HeaderItem",
        UIA_HyperlinkControlTypeId => "UIA.Hyperlink",
        UIA_ImageControlTypeId => "UIA.Image",
        UIA_ListControlTypeId => "UIA.List",
        UIA_ListItemControlTypeId => "UIA.ListItem",
        UIA_MenuBarControlTypeId => "UIA.MenuBar",
        UIA_MenuControlTypeId => "UIA.Menu",
        UIA_MenuItemControlTypeId => "UIA.MenuItem",
        UIA_PaneControlTypeId => "UIA.Pane",
        UIA_ProgressBarControlTypeId => "UIA.ProgressBar",
        UIA_RadioButtonControlTypeId => "UIA.RadioButton",
        UIA_ScrollBarControlTypeId => "UIA.ScrollBar",
        UIA_SemanticZoomControlTypeId => "UIA.SemanticZoom",
        UIA_SeparatorControlTypeId => "UIA.Separator",
        UIA_SliderControlTypeId => "UIA.Slider",
        UIA_SpinnerControlTypeId => "UIA.Spinner",
        UIA_SplitButtonControlTypeId => "UIA.SplitButton",
        UIA_StatusBarControlTypeId => "UIA.StatusBar",
        UIA_TabControlTypeId => "UIA.Tab",
        UIA_TabItemControlTypeId => "UIA.TabItem",
        UIA_TableControlTypeId => "UIA.Table",
        UIA_TextControlTypeId => "UIA.Text",
        UIA_ThumbControlTypeId => "UIA.Thumb",
        UIA_TitleBarControlTypeId => "UIA.TitleBar",
        UIA_ToolBarControlTypeId => "UIA.ToolBar",
        UIA_ToolTipControlTypeId => "UIA.ToolTip",
        UIA_TreeControlTypeId => "UIA.Tree",
        UIA_TreeItemControlTypeId => "UIA.TreeItem",
        UIA_WindowControlTypeId => "UIA.Window",
        _ => "UIA.Unknown",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_made_of_its_content_is_covered() {
        let covered = |parts: &[&str], whole| covers(parts.iter().copied(), whole);
        assert!(covered(&["report.txt"], "report.txt"));
        assert!(covered(&["Inbox", "12"], "Inbox, 12"));
        assert!(covered(&["标题", "正文"], "标题正文"));
        // 名字里有孩子没有的字，或者孩子里根本没有。
        assert!(!covered(&["12"], "Inbox, 12"));
        assert!(!covered(&["Inbox"], "Inbox, 12"));
        assert!(!covered(&[], "Inbox"));
        assert!(!covered(&["Size", "Date"], "report.txt"));
    }

    #[test]
    fn a_slice_counts_utf16_units() {
        assert_eq!(slice("ab\r\n一二\r\ncd", 4..8), "一二\r\n");
        assert_eq!(slice("😀ab", 2..usize::MAX), "ab");
        assert_eq!(slice("ab", 5..9), "");
        assert_eq!(slice("ab", 1..0), "");
    }

    #[test]
    fn every_role_is_a_valid_contract_token() {
        for id in 50000..=50041 {
            let name = role(UIA_CONTROLTYPE_ID(id));
            assert!(name.len() <= 64 && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '.'), "{name}");
            assert_eq!(name == "UIA.Unknown", id == 50041, "{id}");
        }
    }
}
