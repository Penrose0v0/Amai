//! 读前台应用的窗口标题与选中的文字，只在用户主动发起交互时用。
//!
//! 先从控件树里读，读取顺序是焦点控件、它的子控件、它的父控件。控件树看不出有没有选区时（自绘选区的编辑器、
//! 读不出文字的区间），允许的话让目标应用自己复制一次，见 [`super::clipboard`]。
//!
//! 密码框里的选区不返回，也不复制。

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex, PoisonError};
use std::time::{Duration, Instant};

use amai_node_core::platform::{FocusReading, FrontmostApp, SelectionSource};
use objc2::rc::autoreleasepool;
use objc2_app_kit::NSRunningApplication;
use objc2_application_services::{AXTextMarker, AXTextMarkerRange};
use objc2_core_foundation::{CFRange, CFRetained, CFType};
use regex::Regex;

use super::accessibility::is_secure;
use super::ax::{self, AxFailure, AxResult, Element, System};
use super::clipboard;
use super::input::is_secure_event_input_enabled;
use super::permissions::is_accessibility_trusted;

/// 单条消息的时限。
pub(super) const MESSAGE_TIMEOUT: Duration = Duration::from_millis(250);
/// 读标题与选区的总时限，不含复制。
const READ_LIMIT: Duration = Duration::from_millis(1200);

/// 焦点控件自己给不出选区时，往下看这么多个子控件、往上看这么多层父控件。
const CHILD_LIMIT: usize = 20;
const ANCESTOR_LIMIT: usize = 10;
/// 只知道焦点窗口时，在窗口里找网页区域的范围：控件数与层数。
/// 网页里还可以嵌着网页：VS Code 的扩展面板实测在第 16 层。
const WEB_SEARCH_LIMIT: usize = 400;
const WEB_SEARCH_DEPTH: usize = 24;

/// 需要辅助功能权限，没有时一律返回空的结果。
#[derive(Debug, Default)]
pub struct SystemSelectionSource {
    engines: Mutex<HashMap<PathBuf, WebEngine>>,
}

impl SelectionSource for SystemSelectionSource {
    fn prepare(&self, app: &FrontmostApp) {
        if !can_query(app.pid) {
            return;
        }
        autoreleasepool(|_| {
            let system = System::new(MESSAGE_TIMEOUT);
            expose_web_content(&Element::application(&system, app.pid), self.engine(app));
        });
    }

    /// 通常几十毫秒。应用回应得慢时最长约 1.2 秒；允许复制、又确实要复制时再加约 2 秒。
    fn read(&self, app: &FrontmostApp, may_copy: bool) -> FocusReading {
        if !can_query(app.pid) {
            return FocusReading::default();
        }
        autoreleasepool(|_| {
            let system = System::new(MESSAGE_TIMEOUT).with_deadline(Instant::now() + READ_LIMIT);
            let target = Element::application(&system, app.pid);
            let mut reading = FocusReading { window_title: window_title(&target), ..FocusReading::default() };
            // 安全输入开着，说明有密码框拿着键盘。网页里的密码框常常报告成网页区域，选中后还读得到等长的掩码，所以整体不读。
            let selection =
                if is_secure_event_input_enabled() { Ok(Selection::Secure) } else { find_selection(&target) };
            tracing::debug!(selection = describe(&selection), may_copy, "read the selection");
            match selection {
                Ok(Selection::Text(text)) => reading.selected_text = Some(text),
                Ok(Selection::Unclear) if may_copy => {
                    reading.selected_text = clipboard::copy_selection(app.pid);
                    reading.selection_is_copied = reading.selected_text.is_some();
                }
                _ => {}
            }
            reading
        })
    }
}

/// 本进程的窗口不能在后台线程上查询，见 [`super::ax`]。
fn can_query(pid: u32) -> bool {
    pid != std::process::id() && autoreleasepool(|_| is_accessibility_trusted())
}

fn window_title(app: &Element) -> Option<String> {
    app.element("AXFocusedWindow").ok()??.text("AXTitle").ok()?.filter(|title| !title.is_empty())
}

// MARK: 查找选区

enum Selection {
    Text(String),
    /// 看不出：自绘选区的编辑器、读不出文字的区间，或者焦点是空的文本框——有的应用（微信）在消息里选中文字时，
    /// 键盘焦点仍留在输入框里。只有这种情况可以再试复制。
    Unclear,
    /// 在密码框里。
    Secure,
    /// 应用没有焦点。
    NoFocus,
}

/// 查看一个控件的结果。
enum Found {
    Text(String),
    Secure,
    /// 确实没有选中任何文字，不必再看别的控件。
    Empty,
    /// 从这个控件看不出来。
    Nothing,
}

fn describe(selection: &AxResult<Selection>) -> &'static str {
    match selection {
        Ok(Selection::Text(_)) => "text",
        Ok(Selection::Unclear) => "unclear",
        Ok(Selection::Secure) => "secure",
        Ok(Selection::NoFocus) => "no focus",
        Err(_) => "unresponsive",
    }
}

/// 出错只有一种可能：应用没有在时限内回应。
fn find_selection(app: &Element) -> AxResult<Selection> {
    let focused = match app.element("AXFocusedUIElement")? {
        Some(focused) => Some(focused),
        None => app.element("AXFocusedWindow")?,
    };
    let Some(focused) = focused else { return Ok(Selection::NoFocus) };
    if is_password_field(&focused)? {
        return Ok(Selection::Secure);
    }
    let mut found = search_around(&focused, app)?;
    // Chromium 与 Electron 的窗口失去键盘焦点之后（例如助手的面板拿走了它）不再报告焦点控件，只剩焦点窗口：
    // 到窗口里找网页，读网页的选区。
    if matches!(found, Found::Nothing) && focused.text("AXRole")?.as_deref() == Some("AXWindow") {
        found = search_web_areas(focused)?;
    }
    Ok(match found {
        Found::Text(text) => Selection::Text(text),
        Found::Secure => Selection::Secure,
        Found::Empty | Found::Nothing => Selection::Unclear,
    })
}

/// 焦点控件，然后是它的子控件，再是它的父控件。
fn search_around(focused: &Element, app: &Element) -> AxResult<Found> {
    let found = selection_in(focused)?;
    if !matches!(found, Found::Nothing) {
        return Ok(found);
    }
    for child in focused.elements("AXChildren")?.iter().take(CHILD_LIMIT) {
        if is_password_field(child)? {
            continue;
        }
        let found = selection_in(child)?;
        if !matches!(found, Found::Nothing) {
            return Ok(found);
        }
    }
    let mut current = focused.clone();
    for _ in 0..ANCESTOR_LIMIT {
        // 应用元素没有选区；读它的角色还会让 Chromium 与 Electron 打开辅助功能模式。
        let Some(parent) = current.element("AXParent")?.filter(|parent| parent != app) else { break };
        let found = selection_in(&parent)?;
        if !matches!(found, Found::Nothing) {
            return Ok(found);
        }
        if parent.text("AXRole")?.as_deref() == Some("AXWindow") {
            break;
        }
        current = parent;
    }
    Ok(Found::Nothing)
}

/// 由浅入深地在窗口里找有选区的网页。没有选区的网页也继续往里找，见 [`WEB_SEARCH_DEPTH`]。
fn search_web_areas(window: Element) -> AxResult<Found> {
    let mut queue = VecDeque::from([(window, 0)]);
    let mut queued = 1;
    while let Some((element, depth)) = queue.pop_front() {
        if element.text("AXRole")?.as_deref() == Some("AXWebArea") {
            let found = selection_in(&element)?;
            if matches!(found, Found::Text(_) | Found::Secure) {
                return Ok(found);
            }
        }
        if depth == WEB_SEARCH_DEPTH || queued == WEB_SEARCH_LIMIT {
            continue;
        }
        for child in element.elements("AXChildren")?.into_iter().take(WEB_SEARCH_LIMIT - queued) {
            queue.push_back((child, depth + 1));
            queued += 1;
        }
    }
    Ok(Found::Nothing)
}

/// 一个控件的选区。调用之前先确认它不是密码框。
fn selection_in(element: &Element) -> AxResult<Found> {
    if let Some(text) = element.text("AXSelectedText")?.filter(|text| !text.is_empty()) {
        return Ok(readable(text));
    }
    let range = ax::optional(element.get("AXSelectedTextRange"))?;
    let range = range.and_then(|value| Some((ax::range(&value)?, value)));
    // 网页的选区用不透明的标记表示。先于按区间读：Chromium 按区间给出的文字会丢掉附件的占位符，与区间对不上。
    if let Some(marked) = ax::optional(element.get("AXSelectedTextMarkerRange"))? {
        let text = ax::optional(element.get_for("AXStringForTextMarkerRange", &marked))?;
        if let Some(text) = text.and_then(|text| ax::text(&text)).filter(|text| !text.is_empty()) {
            let caret = range.filter(|(range, _)| range.length == 0).map(|(range, _)| range.location);
            return check_marked(element, &marked, caret, text);
        }
    }
    let Some((range, value)) = range.filter(|(range, _)| range.location >= 0 && range.length > 0) else {
        return Ok(Found::Nothing);
    };
    let text = ax::optional(element.get_for("AXStringForRange", &value))?.and_then(|text| ax::text(&text));
    let text = match text.filter(|text| !text.is_empty()) {
        Some(text) => Some(text),
        None => element.text("AXValue")?.and_then(|value| slice(&value, range)),
    };
    Ok(text.map_or(Found::Nothing, readable))
}

/// 网页给出的选区要不要用。`caret` 是这个控件自己报告的空选区的位置。
fn check_marked(element: &Element, marked: &CFType, caret: Option<isize>, text: String) -> AxResult<Found> {
    let Found::Text(text) = readable(text) else { return Ok(Found::Nothing) };
    let Some([start, end]) = marker_ends(marked) else { return Ok(Found::Nothing) };
    // 判断不了选区在哪个控件里就不用它：可能是密码框的掩码，会暴露长度。
    let Some(first) = element_at(element, &start)? else { return Ok(Found::Nothing) };
    if is_inside_password_field(&first)? {
        return Ok(Found::Secure);
    }
    // 空的文本框也可能给出文字：那是网页别处的选区，键盘焦点留在一个隐藏的输入框上，照用。
    // 两端都落在这个文本框里，才说明它确实是空的。
    if let Some(caret) = caret
        && is_empty_text_control(element, caret)?
        && is_inside(&first, element)?
        && let Some(last) = element_at(element, &end)?
        && is_inside(&last, element)?
    {
        return Ok(Found::Empty);
    }
    Ok(Found::Text(text))
}

fn marker_ends(marked: &CFType) -> Option<[CFRetained<AXTextMarker>; 2]> {
    let range = marked.downcast_ref::<AXTextMarkerRange>()?;
    // SAFETY: `range` 是有效的标记区间；取得的两端由我们释放。
    Some(unsafe { [range.start_marker(), range.end_marker()] })
}

fn element_at<'a>(page: &Element<'a>, marker: &AXTextMarker) -> AxResult<Option<Element<'a>>> {
    Ok(ax::optional(page.get_for("AXUIElementForTextMarker", marker))?.and_then(|element| page.wrap(element)))
}

fn is_password_field(element: &Element) -> AxResult<bool> {
    let role = element.text("AXRole")?.unwrap_or_default();
    Ok(is_secure(&role, element.text("AXSubrole")?.as_deref()))
}

/// 标记所在的是密码框里面的文字，不是密码框本身。
fn is_inside_password_field(element: &Element) -> AxResult<bool> {
    const LEVELS: usize = 3;
    let mut current = element.clone();
    for _ in 0..LEVELS {
        if is_password_field(&current)? {
            return Ok(true);
        }
        let Some(parent) = current.element("AXParent")? else { break };
        current = parent;
    }
    Ok(false)
}

fn is_inside(element: &Element, container: &Element) -> AxResult<bool> {
    const LEVELS: usize = 32;
    let mut current = element.clone();
    for _ in 0..LEVELS {
        if current == *container {
            return Ok(true);
        }
        if matches!(current.text("AXRole")?.as_deref(), Some("AXWebArea" | "AXWindow" | "AXApplication")) {
            break;
        }
        let Some(parent) = current.element("AXParent")? else { break };
        current = parent;
    }
    Ok(false)
}

/// 真的什么都没选的文本框。自绘的编辑器选中文字时也可能回答一个空区间，但不会声明支持它，或者位置不对。
fn is_empty_text_control(element: &Element, caret: isize) -> AxResult<bool> {
    let role = element.text("AXRole")?;
    if !matches!(role.as_deref(), Some("AXTextField" | "AXTextArea" | "AXComboBox"))
        || !element.attribute_names()?.iter().any(|name| name == "AXSelectedTextRange")
    {
        return Ok(false);
    }
    let length = ax::optional(element.get("AXNumberOfCharacters"))?.and_then(|length| ax::integer(&length));
    Ok(caret >= 0 && length.is_none_or(|length| caret as i64 <= length))
}

// MARK: 文字

fn readable(text: String) -> Found {
    if has_content(&text) { Found::Text(text) } else { Found::Nothing }
}

/// 有没有能读的文字。空白、控制字符、不可见字符与附件的占位符（U+FFFC）不算；只有圆点的是密码框的掩码，也不算。
pub(super) fn has_content(text: &str) -> bool {
    static CONTENT: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"[^\s\p{Cc}\p{Cf}\p{Default_Ignorable_Code_Point}\x{FFFC}\x{2022}\x{25CF}]")
            .expect("a valid pattern")
    });
    CONTENT.is_match(text)
}

/// 控件树的区间以 UTF-16 码元计。越界、切开了一个字符时为 `None`。
fn slice(text: &str, range: CFRange) -> Option<String> {
    let start = usize::try_from(range.location).ok()?;
    let end = start.checked_add(usize::try_from(range.length).ok()?)?;
    let units: Vec<u16> = text.encode_utf16().collect();
    String::from_utf16(units.get(start..end)?).ok()
}

// MARK: 网页内容

/// 应用用来显示网页的引擎。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum WebEngine {
    /// 浏览器，以及内嵌 Chromium（CEF）的应用。
    Chromium,
    Electron,
    /// Safari 等：网页内容一直读得到。
    Other,
}

/// 让 Chromium 与 Electron 开始提供网页内容的控件树。它们平时不提供，打开之后要过一会儿才读得到。
fn expose_web_content(app: &Element, engine: WebEngine) {
    let result = match engine {
        // Chromium 给辅助工具用的开关。`AXEnhancedUserInterface` 也有同样的作用，但会让窗口的移动带上动画。
        // 不认识这个开关的版本（Chrome 159）与 Electron 一样，读一次角色就够。
        WebEngine::Chromium => match app.turn_on("AXManualAccessibility") {
            Err(AxFailure::Unavailable | AxFailure::Broken) => app.get("AXRole").map(drop),
            result => result,
        },
        // 只读一次应用的角色，它就会进入基本的辅助模式。上面的开关在它们那里等于"有屏幕阅读器"：
        // VS Code 会弹出提示，并把编辑器切换到读屏模式。
        WebEngine::Electron => app.get("AXRole").map(drop),
        WebEngine::Other => return,
    };
    if let Err(failure) = result {
        tracing::debug!(?engine, ?failure, "could not ask for web content");
    }
}

impl SystemSelectionSource {
    fn engine(&self, app: &FrontmostApp) -> WebEngine {
        /// 用过的应用不会有这么多；真到了就清空重来，查一次只是读一个目录。
        const CACHE_CAPACITY: usize = 256;

        if app.app_id.as_deref().is_some_and(is_chromium_browser) {
            return WebEngine::Chromium;
        }
        let Some(bundle) = bundle_path(app.pid) else { return WebEngine::Other };
        let mut engines = self.engines.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(engine) = engines.get(&bundle) {
            return *engine;
        }
        let engine = engine_of_frameworks(&frameworks(&bundle));
        if engines.len() >= CACHE_CAPACITY {
            engines.clear();
        }
        engines.insert(bundle, engine);
        engine
    }
}

/// 自带的框架不叫 Chromium 的浏览器。
fn is_chromium_browser(app_id: &str) -> bool {
    const BROWSERS: [&str; 13] = [
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev",
        "com.brave.Browser",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "company.thebrowser.Browser",
        "company.thebrowser.dia",
    ];
    BROWSERS.iter().any(|browser| browser.eq_ignore_ascii_case(app_id))
}

fn bundle_path(pid: u32) -> Option<PathBuf> {
    let app = NSRunningApplication::runningApplicationWithProcessIdentifier(libc::pid_t::try_from(pid).ok()?)?;
    Some(PathBuf::from(app.bundleURL()?.path()?.to_string()))
}

/// 应用包里自带的框架的名字。没有这个目录、读不到时为空。
fn frameworks(bundle: &Path) -> Vec<String> {
    let entries = std::fs::read_dir(bundle.join("Contents/Frameworks")).into_iter().flatten();
    entries.flatten().map(|entry| entry.file_name().to_string_lossy().into_owned()).collect()
}

fn engine_of_frameworks(names: &[String]) -> WebEngine {
    let any = |matches: fn(&str) -> bool| names.iter().any(|name| matches(&name.to_lowercase()));
    if any(|name| name.starts_with("electron framework")) {
        WebEngine::Electron
    } else if any(|name| name.contains("chromium") || name.contains("chrome framework")) {
        WebEngine::Chromium
    } else {
        WebEngine::Other
    }
}

#[cfg(test)]
mod tests {
    use std::ptr::NonNull;

    use super::super::ax::AxFailure;
    use super::super::ax::fake::{self, FakeServer};
    use super::*;

    const SECRET: &str = "synthetic-not-a-secret";

    /// 查找的结果，写成便于比较的形式。
    fn find(app: &Element) -> Result<String, &'static str> {
        match find_selection(app) {
            Ok(Selection::Text(text)) => Ok(text),
            other => Err(describe(&other)),
        }
    }

    fn app<'a>(server: &'a FakeServer, focused: &Element) -> Element<'a> {
        server.element(&[("AXFocusedUIElement", fake::handle(focused))])
    }

    fn password_field(server: &FakeServer) -> Element<'_> {
        server.element(&[
            ("AXRole", fake::text("AXTextField")),
            ("AXSubrole", fake::text("AXSecureTextField")),
            ("AXSelectedText", fake::text(SECRET)),
            ("AXSelectedTextRange", fake::range(0, 5)),
            ("AXValue", fake::text(SECRET)),
        ])
    }

    /// 网页选区的标记：两端各一个字节。
    fn marked(start: u8, end: u8) -> ax::Value {
        // SAFETY: 指针在调用期间有效，内容会被复制。
        unsafe {
            let marker = |byte: &u8| AXTextMarker::new(None, NonNull::from(byte), 1);
            AXTextMarkerRange::new(None, &marker(&start), &marker(&end)).into()
        }
    }

    /// 给控件加上网页选区：文字是 `text`，两端分别落在 `start` 与 `end` 里。
    fn mark(server: &FakeServer, element: &Element, text: &'static str, start: &Element, end: &Element) {
        server.set(element, "AXSelectedTextMarkerRange", marked(1, 2));
        server.answer(element, "AXStringForTextMarkerRange", move |range| {
            range.downcast_ref::<AXTextMarkerRange>().map(|_| fake::text(text))
        });
        let ends = [fake::handle(start), fake::handle(end)];
        server.answer(element, "AXUIElementForTextMarker", move |marker| {
            let marker = marker.downcast_ref::<AXTextMarker>()?;
            // SAFETY: 标记里正好有一个字节。
            let byte = unsafe { *marker.byte_ptr().as_ptr() };
            ends.get(usize::from(byte) - 1).cloned()
        });
    }

    #[test]
    fn the_focused_control_is_asked_first() {
        let server = FakeServer::default();
        let field = server.element(&[("AXSelectedText", fake::text("选中的文字"))]);
        assert_eq!(find(&app(&server, &field)), Ok("选中的文字".into()));
        // 应用没有回答焦点控件时用焦点窗口。
        let app = server.element(&[("AXFocusedWindow", fake::handle(&field))]);
        assert_eq!(find(&app), Ok("选中的文字".into()));
        assert_eq!(find(&server.element(&[])), Err("no focus"));
        assert!(!server.has_effects());
    }

    #[test]
    fn a_range_without_text_is_resolved_against_the_control() {
        let server = FakeServer::default();
        let field = server.element(&[("AXSelectedTextRange", fake::range(1, 2)), ("AXValue", fake::text("a😀b中文"))]);
        assert_eq!(find(&app(&server, &field)), Ok("😀".into()));
        server.answer(&field, "AXStringForRange", |range| {
            (ax::range(range)?.length == 2).then(|| fake::text("from the range"))
        });
        assert_eq!(find(&app(&server, &field)), Ok("from the range".into()));
    }

    #[test]
    fn nearby_controls_are_searched_and_the_application_is_not() {
        let server = FakeServer::default();
        let blank = server.element(&[("AXSelectedText", fake::text(" \n"))]);
        let inner = server.element(&[("AXSelectedText", fake::text("in a child"))]);
        let focused = server.container("AXGroup", &[&blank, &inner]);
        assert_eq!(find(&app(&server, &focused)), Ok("in a child".into()));

        let focused = server.container("AXGroup", &[]);
        let group = server.container("AXGroup", &[&focused]);
        let window = server.container("AXWindow", &[&group]);
        let app = app(&server, &focused);
        server.set(&window, "AXParent", fake::handle(&app));
        assert_eq!(find(&app), Err("unclear"));
        assert_eq!(server.queries(&app), ["AXFocusedUIElement"]);
        server.set(&window, "AXSelectedText", fake::text("in a parent"));
        assert_eq!(find(&app), Ok("in a parent".into()));
    }

    #[test]
    fn password_fields_are_never_asked_for_their_text() {
        let server = FakeServer::default();
        let focused = password_field(&server);
        assert_eq!(find(&app(&server, &focused)), Err("secure"));

        let nearby = password_field(&server);
        let other = server.element(&[("AXSelectedText", fake::text("user name"))]);
        let form = server.container("AXGroup", &[&nearby, &other]);
        assert_eq!(find(&app(&server, &form)), Ok("user name".into()));

        for field in [&focused, &nearby] {
            assert_eq!(server.queries(field), ["AXRole", "AXSubrole"]);
        }
    }

    /// 网页里的密码框：选区由整个网页报告，起点在密码框内部的一层里。
    #[test]
    fn a_web_selection_that_starts_in_a_password_field_is_not_returned() {
        let server = FakeServer::default();
        let inner = server.container("AXGroup", &[]);
        let field = server.container("AXTextField", &[&inner]);
        server.set(&field, "AXSubrole", fake::text("AXSecureTextField"));
        let page = server.container("AXWebArea", &[&field]);
        mark(&server, &page, SECRET, &inner, &inner);
        assert_eq!(find(&app(&server, &page)), Err("secure"));

        // 说不出在哪个控件里的也不用。
        server.answer(&page, "AXUIElementForTextMarker", |_| None);
        assert_eq!(find(&app(&server, &page)), Err("unclear"));
        // 掩码不是文字。
        mark(&server, &page, "••••", &page, &page);
        assert_eq!(find(&app(&server, &page)), Err("unclear"));
    }

    /// 键盘焦点留在隐藏的输入框上、选区在网页别处时，输入框也会给出文字。
    #[test]
    fn an_empty_web_text_field_reports_the_selection_only_when_it_is_elsewhere() {
        let server = FakeServer::default();
        let field = server.container("AXTextArea", &[]);
        server.set(&field, "AXSelectedTextRange", fake::range(0, 0));
        server.set(&field, "AXNumberOfCharacters", fake::number(0));
        let paragraph = server.container("AXGroup", &[]);
        server.container("AXWebArea", &[&field, &paragraph]);
        mark(&server, &field, "elsewhere", &paragraph, &paragraph);
        assert_eq!(find(&app(&server, &field)), Ok("elsewhere".into()));
        mark(&server, &field, "inside", &field, &field);
        assert_eq!(find(&app(&server, &field)), Err("unclear"));
        // 位置不合理的空区间不能说明什么。
        server.set(&field, "AXSelectedTextRange", fake::range(7, 0));
        assert_eq!(find(&app(&server, &field)), Ok("inside".into()));
    }

    /// 窗口失去键盘焦点之后，Chromium 只报告焦点窗口。
    #[test]
    fn nested_web_pages_are_searched_when_only_the_window_is_known() {
        let server = FakeServer::default();
        let panel = server.container("AXWebArea", &[]);
        server.set(&panel, "AXSelectedText", fake::text("in the panel"));
        let group = server.container("AXGroup", &[&panel]);
        let page = server.container("AXWebArea", &[&group]);
        let window = server.container("AXWindow", &[&page]);
        assert_eq!(find(&app(&server, &window)), Ok("in the panel".into()));
        // 不是窗口时不做这样的搜索。
        let toolbar = server.container("AXToolbar", &[&server.container("AXGroup", &[&page])]);
        assert_eq!(find(&app(&server, &toolbar)), Err("unclear"));
    }

    #[test]
    fn the_search_for_web_pages_is_bounded() {
        let server = FakeServer::default();
        let rows: Vec<_> = (0..1000).map(|_| server.element(&[])).collect();
        let window = server.container("AXWindow", &rows.iter().collect::<Vec<_>>());
        assert_eq!(find(&app(&server, &window)), Err("unclear"));
        assert_eq!(server.queries(&rows[WEB_SEARCH_LIMIT - 2]), ["AXRole"]);
        assert!(server.queries(&rows[WEB_SEARCH_LIMIT - 1]).is_empty());
    }

    /// 没有回应的应用不再问下去，也不会去复制：结果不是"看不出"。
    #[test]
    fn a_read_that_is_cut_short_is_not_unclear() {
        let server = FakeServer::default();
        let children: Vec<_> = (0..5).map(|_| server.element(&[])).collect();
        let focused = server.container("AXGroup", &children.iter().collect::<Vec<_>>());
        let app = app(&server, &focused);
        assert_eq!(find(&app), Err("unclear"));
        let complete = server.query_count();
        for answers in 0..complete {
            server.stop_responding_after(answers);
            assert_eq!(find(&app), Err("unresponsive"), "after {answers} answers");
        }
    }

    #[test]
    fn invisible_text_is_not_content() {
        for text in ["hello", " 你好 ", "\u{FFFC} caption", "0", "🙂"] {
            assert!(has_content(text), "{text:?}");
        }
        for text in ["", " \n\t", "\u{FFFC}", "\u{200B}\u{FEFF}", "\u{AD}", "••••", "\u{E0020}", "\u{85}\u{2028}"]
        {
            assert!(!has_content(text), "{text:?}");
        }
    }

    #[test]
    fn slices_count_utf16_units() {
        let slice = |location, length| slice("a😀b中文", CFRange { location, length });
        assert_eq!(slice(1, 2).as_deref(), Some("😀"));
        assert_eq!(slice(4, 2).as_deref(), Some("中文"));
        assert_eq!(slice(6, 0).as_deref(), Some(""));
        assert_eq!(slice(5, 2), None);
        assert_eq!(slice(-1, 1), None);
        assert_eq!(slice(1, 1), None);
        assert_eq!(slice(1, isize::MAX), None);
    }

    #[test]
    fn web_engines_are_told_apart_by_their_frameworks() {
        let engine = |names: &[&str]| engine_of_frameworks(&names.iter().map(ToString::to_string).collect::<Vec<_>>());
        assert_eq!(engine(&["Electron Framework.framework", "Squirrel.framework"]), WebEngine::Electron);
        assert_eq!(engine(&["Google Chrome Framework.framework"]), WebEngine::Chromium);
        assert_eq!(engine(&["Chromium Embedded Framework.framework"]), WebEngine::Chromium);
        assert_eq!(engine(&["Sparkle.framework"]), WebEngine::Other);
        assert_eq!(engine(&[]), WebEngine::Other);
        assert!(is_chromium_browser("com.microsoft.EdgeMac") && !is_chromium_browser("com.apple.Safari"));
    }

    /// VS Code 等把开关当作有屏幕阅读器在场，会改变自己的行为；原生应用什么都不需要。
    #[test]
    fn only_chromium_is_switched_on() {
        for (engine, queries, effects) in [
            (WebEngine::Chromium, &["(set)"][..], &["AXManualAccessibility"][..]),
            (WebEngine::Electron, &["AXRole"], &[]),
            (WebEngine::Other, &[], &[]),
        ] {
            let server = FakeServer::default();
            let app = server.element(&[]);
            expose_web_content(&app, engine);
            assert_eq!(server.queries(&app), queries, "{engine:?}");
            assert_eq!(server.effects(&app), effects, "{engine:?}");
        }
    }

    #[test]
    fn a_browser_without_the_switch_is_asked_for_its_role() {
        let server = FakeServer::default();
        let app = server.element(&[("AXRole", fake::text("AXApplication"))]);
        server.refuse_changes(&app);
        expose_web_content(&app, WebEngine::Chromium);
        assert_eq!(server.queries(&app), ["(set)", "AXRole"]);
    }

    #[test]
    fn without_permission_or_for_the_own_process_nothing_is_read() {
        let source = SystemSelectionSource::default();
        let own = FrontmostApp { name: None, app_id: None, pid: std::process::id() };
        source.prepare(&own);
        assert!(source.read(&own, true) == FocusReading::default());
        assert!(!can_query(own.pid));
        assert_eq!(can_query(1), is_accessibility_trusted());
        // 时限用完等于没有回应。
        let expired = System::new(MESSAGE_TIMEOUT).with_deadline(Instant::now());
        let app = Element::application(&expired, own.pid);
        assert!(matches!(find_selection(&app), Err(AxFailure::Unresponsive)));
    }
}
