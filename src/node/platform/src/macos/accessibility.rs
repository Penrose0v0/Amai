//! 读一个窗口的控件树。遍历与隐私保护在 [`amai_node_core::ax`] 里，这里只逐个元素取数据。
//!
//! **没有副作用**：
//!
//! - 不设置 `AXManualAccessibility`、`AXEnhancedUserInterface`。Chromium 与 Electron 应用没有打开辅助功能时，
//!   读到的只有窗口外壳，网页内容读不到：如实返回，不去打开它。
//! - 对**应用元素**只查 `AXWindows`，不读它的 `AXRole`：Chromium 与 Electron 把后者当作"有辅助技术在场"的信号，
//!   会给整个进程打开辅助功能模式。

use std::time::Duration;

use amai_node_core::ax::{AxContent, AxFetch, AxStructure, AxTreeSource, match_window, read_tree};
use amai_node_core::capture::{AxCapture, AxUnavailable, EditableRole};
use amai_node_core::platform::{AccessibilityReader, AxReadLimits, AxTarget};
use objc2::rc::autoreleasepool;

use super::ax::{self, Attributes, AxFailure, AxResult, Element, Server, System, Value};
use super::permissions::is_accessibility_trusted;

/// 单条消息的时限。整次读取的缺省时限是 250 ms：目标应用已经这么久没有回应，再等也读不到多少。
const MESSAGE_TIMEOUT: Duration = Duration::from_millis(200);

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemAccessibilityReader;

impl AccessibilityReader for SystemAccessibilityReader {
    fn read(&self, target: &AxTarget, limits: &AxReadLimits) -> AxCapture {
        // 本进程的窗口不能在后台线程上查询，见 [`super::ax`]。
        if target.pid == std::process::id() {
            return Err(AxUnavailable::WindowNotFound);
        }
        let system = System::new(MESSAGE_TIMEOUT);
        autoreleasepool(|_| read_tree(&WindowTree::new(&system, is_accessibility_trusted()), target, limits))
    }
}

/// 一次读取。各步要取的属性事先列好，每个元素每一步只用一次往返。
struct WindowTree<'a> {
    server: &'a dyn Server,
    is_trusted: bool,
    window: Attributes<3>,
    structure: Attributes<7>,
    content: Attributes<3>,
    text_area: Attributes<3>,
}

impl<'a> WindowTree<'a> {
    fn new(server: &'a dyn Server, is_trusted: bool) -> Self {
        Self {
            server,
            is_trusted,
            window: Attributes::new(["AXTitle", "AXPosition", "AXSize"]),
            structure: Attributes::new([
                "AXRole",
                "AXSubrole",
                "AXPosition",
                "AXSize",
                "AXChildren",
                "AXVisibleRows",
                "AXFocused",
            ]),
            content: Attributes::new(["AXTitle", "AXValue", "AXDescription"]),
            text_area: Attributes::new(["AXTitle", "AXDescription", "AXVisibleCharacterRange"]),
        }
    }

    fn find_window(&self, app: &Element<'a>, target: &AxTarget) -> AxResult<Option<Element<'a>>> {
        let windows = app.wrap_all(&*app.get("AXWindows")?).ok_or(AxFailure::Unavailable)?;
        let mut candidates = Vec::new();
        let mut descriptions = Vec::new();
        for window in windows {
            let Some([title, position, size]) = ax::optional(window.get_all(&self.window))? else { continue };
            let frame = position.zip(size).and_then(|(position, size)| ax::frame(&position, &size));
            descriptions.push((text(title), frame));
            candidates.push(window);
        }
        let index = match_window(target.title.as_deref(), &target.frame, &descriptions);
        Ok(index.map(|index| candidates.swap_remove(index)))
    }

    fn read_structure(&self, element: &Element<'a>) -> AxResult<AxStructure<Element<'a>>> {
        let [role, subrole, position, size, children, visible_rows, focused] = element.get_all(&self.structure)?;
        // 没有报告角色的元素照样保留它的位置与文字。
        let role = text(role).filter(|role| !role.is_empty()).unwrap_or_else(|| "AXUnknown".into());
        let subrole = text(subrole);
        Ok(AxStructure {
            editable: editable_role(&role, subrole.as_deref()),
            is_secure: is_secure(&role, subrole.as_deref()),
            clips_children: matches!(&*role, "AXScrollArea" | "AXWebArea"),
            frame: position.zip(size).and_then(|(position, size)| ax::frame(&position, &size)),
            children: children.and_then(|children| element.wrap_all(&children)).unwrap_or_default(),
            visible_rows: visible_rows.and_then(|rows| element.wrap_all(&rows)),
            is_focused: focused.and_then(|focused| ax::flag(&focused)).unwrap_or(false),
            platform_role: role,
        })
    }

    fn read_content(&self, element: &Element) -> AxResult<AxContent> {
        let [title, value, description] = element.get_all(&self.content)?;
        Ok(AxContent { title: text(title), value: text(value), description: text(description) })
    }

    /// 多行文本区的值可能是整篇文档、整个终端回滚区：先问可见的字符范围，只取那一段。答不出来的才读整个值。
    fn read_text_area(&self, element: &Element) -> AxResult<AxContent> {
        let [title, description, visible] = element.get_all(&self.text_area)?;
        let visible = visible.filter(|visible| ax::range(visible).is_some_and(|range| range.length > 0));
        let mut value = match visible {
            Some(visible) => text(ax::optional(element.get_for("AXStringForRange", &visible))?),
            None => None,
        };
        if value.is_none() {
            value = text(ax::optional(element.get("AXValue"))?);
        }
        Ok(AxContent { title: text(title), value, description: text(description) })
    }
}

impl<'a> AxTreeSource for WindowTree<'a> {
    type Element = Element<'a>;

    fn is_trusted(&self) -> bool {
        self.is_trusted
    }

    fn window(&self, target: &AxTarget) -> AxFetch<Option<Element<'a>>> {
        fetched(self.find_window(&Element::application(self.server, target.pid), target))
    }

    fn structure(&self, element: &Element<'a>) -> AxFetch<AxStructure<Element<'a>>> {
        fetched(self.read_structure(element))
    }

    fn content(&self, element: &Element<'a>, structure: &AxStructure<Element<'a>>) -> AxFetch<AxContent> {
        fetched(if structure.platform_role == "AXTextArea" {
            self.read_text_area(element)
        } else {
            self.read_content(element)
        })
    }
}

fn fetched<T>(result: AxResult<T>) -> AxFetch<T> {
    match result {
        Ok(value) => AxFetch::Value(value),
        Err(AxFailure::Unavailable) => AxFetch::Failed,
        Err(AxFailure::Broken) => AxFetch::Broken,
        Err(AxFailure::Unresponsive) => AxFetch::Unresponsive,
    }
}

fn text(value: Option<Value>) -> Option<String> {
    ax::text(&*value?)
}

/// 密码框。标准控件用子角色报告，少数自绘的应用直接用作角色。
pub(super) fn is_secure(role: &str, subrole: Option<&str>) -> bool {
    const SECURE: &str = "AXSecureTextField";
    role == SECURE || subrole == Some(SECURE)
}

fn editable_role(role: &str, subrole: Option<&str>) -> Option<EditableRole> {
    match (role, subrole) {
        // 系统的搜索框是带子角色的单行文本框。
        ("AXSearchField", _) | (_, Some("AXSearchField")) => Some(EditableRole::SearchField),
        ("AXTextField", _) => Some(EditableRole::TextField),
        ("AXTextArea", _) => Some(EditableRole::TextArea),
        ("AXComboBox", _) => Some(EditableRole::ComboBox),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use amai_node_core::capture::{AxSnapshot, AxTruncation};
    use amai_node_core::geometry::Rect;

    use super::super::ax::fake::{self, FakeServer};
    use super::*;

    const WINDOW: Rect = Rect::new(100.0, 100.0, 800.0, 600.0);

    fn place(server: &FakeServer, element: &Element, frame: Rect) {
        server.set(element, "AXPosition", fake::point(frame.x, frame.y));
        server.set(element, "AXSize", fake::size(frame.width, frame.height));
    }

    /// 窗口里的一个控件，`row` 是第几行。
    fn control<'a>(server: &'a FakeServer, row: i32, attributes: &[(&str, Value)]) -> Element<'a> {
        let control = server.element(attributes);
        place(server, &control, Rect::new(120.0, 120.0 + 30.0 * f64::from(row), 300.0, 24.0));
        control
    }

    fn window<'a>(server: &'a FakeServer, title: &str, children: &[&Element]) -> Element<'a> {
        let window = server.container("AXWindow", children);
        server.set(&window, "AXTitle", fake::text(title));
        place(server, &window, WINDOW);
        window
    }

    fn app<'a>(server: &'a FakeServer, windows: &[&Element]) -> Element<'a> {
        server.element(&[("AXWindows", fake::elements(windows))])
    }

    fn target(app: &Element, title: &str) -> AxTarget {
        AxTarget {
            window_id: 1,
            pid: fake::pid(app),
            title: Some(title.into()),
            frame: WINDOW,
            visible_region: vec![WINDOW],
        }
    }

    fn read(server: &FakeServer, target: &AxTarget) -> AxCapture {
        read_tree(&WindowTree::new(server, true), target, &AxReadLimits::default())
    }

    fn roles_and_texts(snapshot: &AxSnapshot) -> Vec<(&str, String)> {
        snapshot.nodes.iter().map(|node| (&*node.platform_role, node.texts().join("/"))).collect()
    }

    #[test]
    fn controls_are_read_with_their_text_state_and_position() {
        let server = FakeServer::default();
        let label = control(&server, 0, &[("AXRole", fake::text("AXStaticText")), ("AXValue", fake::text("标签"))]);
        let field = control(
            &server,
            1,
            &[
                ("AXRole", fake::text("AXTextField")),
                ("AXSubrole", fake::text("AXSearchField")),
                ("AXTitle", fake::text("搜索")),
                ("AXValue", fake::text("query")),
                ("AXFocused", fake::flag(true)),
            ],
        );
        // 值不是文字的控件（复选框、滑块）只留标题与描述。
        let checkbox = control(
            &server,
            2,
            &[
                ("AXRole", fake::text("AXCheckBox")),
                ("AXValue", fake::number(1)),
                ("AXDescription", fake::text("同意")),
            ],
        );
        let unnamed = control(&server, 3, &[("AXValue", fake::text("自绘的控件"))]);
        let window = window(&server, "文档", &[&label, &field, &checkbox, &unnamed]);
        let app = app(&server, &[&window]);

        let snapshot = read(&server, &target(&app, "文档")).unwrap();
        assert_eq!(
            roles_and_texts(&snapshot),
            [
                ("AXWindow", "文档".into()),
                ("AXStaticText", "标签".into()),
                ("AXTextField", "搜索/query".into()),
                ("AXCheckBox", "同意".into()),
                ("AXUnknown", "自绘的控件".to_owned()),
            ]
        );
        let field = &snapshot.nodes[2];
        assert_eq!(field.editable, Some(EditableRole::SearchField));
        assert_eq!(field.frame, Some(Rect::new(120.0, 150.0, 300.0, 24.0)));
        assert!(field.is_focused && !snapshot.nodes[1].is_focused);
        assert_eq!((snapshot.nodes[0].child_count, field.depth), (4, 1));
        assert!(!snapshot.is_truncated());
    }

    /// 读应用元素的 `AXRole`、设置任何属性都会让 Chromium 与 Electron 打开辅助功能模式。
    #[test]
    fn the_application_is_asked_only_for_its_windows() {
        let server = FakeServer::default();
        let window = window(&server, "文档", &[]);
        let app = app(&server, &[&window]);
        read(&server, &target(&app, "文档")).unwrap();
        assert_eq!(server.queries(&app), ["AXWindows"]);
        assert!(!server.has_effects());
    }

    #[test]
    fn password_fields_are_located_but_never_asked_for_text() {
        let server = FakeServer::default();
        let secret = [("AXValue", fake::text("synthetic-not-a-secret")), ("AXTitle", fake::text("title"))];
        let by_subrole = [("AXRole", fake::text("AXTextField")), ("AXSubrole", fake::text("AXSecureTextField"))];
        let fields = [
            control(&server, 0, &[&by_subrole[..], &secret[..]].concat()),
            control(&server, 1, &[&[("AXRole", fake::text("AXSecureTextField"))][..], &secret[..]].concat()),
        ];
        let window = window(&server, "登录", &[&fields[0], &fields[1]]);
        let app = app(&server, &[&window]);

        let snapshot = read(&server, &target(&app, "登录")).unwrap();
        assert_eq!(
            snapshot.secure_field_frames,
            [Rect::new(120.0, 120.0, 300.0, 24.0), Rect::new(120.0, 150.0, 300.0, 24.0)]
        );
        assert_eq!(snapshot.text(), "登录");
        for field in &fields {
            assert_eq!(
                server.queries(field),
                ["AXRole,AXSubrole,AXPosition,AXSize,AXChildren,AXVisibleRows,AXFocused"]
            );
        }
    }

    #[test]
    fn long_text_areas_give_only_the_visible_part() {
        let server = FakeServer::default();
        let area = |row, attributes: &[(&str, Value)]| {
            let whole = [("AXRole", fake::text("AXTextArea")), ("AXValue", fake::text("whole document"))];
            control(&server, row, &[&whole[..], attributes].concat())
        };
        let scrolled = area(0, &[("AXVisibleCharacterRange", fake::range(6, 8))]);
        server.answer(&scrolled, "AXStringForRange", |range| {
            (ax::range(range)?.location == 6).then(|| fake::text("document"))
        });
        let unscrollable = area(1, &[]);
        let without_text_for_range = area(2, &[("AXVisibleCharacterRange", fake::range(0, 5))]);
        let window = window(&server, "", &[&scrolled, &unscrollable, &without_text_for_range]);
        let app = app(&server, &[&window]);

        let snapshot = read(&server, &target(&app, "")).unwrap();
        let values: Vec<_> = snapshot.nodes[1..].iter().map(|node| node.value.as_deref().unwrap()).collect();
        assert_eq!(values, ["document", "whole document", "whole document"]);
        assert!(!server.queries(&scrolled).contains(&"AXValue".into()));
    }

    #[test]
    fn only_the_visible_rows_of_a_table_are_visited() {
        let server = FakeServer::default();
        let rows: Vec<_> = (0..200).map(|_| control(&server, 1, &[("AXRole", fake::text("AXRow"))])).collect();
        let table = server.container("AXTable", &rows.iter().collect::<Vec<_>>());
        place(&server, &table, WINDOW);
        server.set(&table, "AXVisibleRows", fake::elements(&[&rows[100], &rows[101]]));
        let window = window(&server, "", &[&table]);
        let app = app(&server, &[&window]);

        let snapshot = read(&server, &target(&app, "")).unwrap();
        assert_eq!(snapshot.visited_count, 4);
        assert_eq!(snapshot.nodes[1].child_count, 200);
        assert!(server.queries(&rows[0]).is_empty() && !server.queries(&rows[100]).is_empty());
    }

    #[test]
    fn stacked_windows_are_told_apart_by_title_or_not_at_all() {
        let server = FakeServer::default();
        let first = window(&server, "标签页一", &[]);
        let second = window(&server, "标签页二", &[]);
        let unplaced = server.container("AXWindow", &[]);
        let app = app(&server, &[&unplaced, &first, &second]);
        let title_read = |title| read(&server, &target(&app, title)).map(|snapshot| snapshot.text());
        assert_eq!(title_read("标签页二"), Ok("标签页二".into()));
        assert_eq!(title_read("标签页三"), Err(AxUnavailable::WindowNotFound));
        server.set(&first, "AXTitle", fake::text("标签页二"));
        assert_eq!(title_read("标签页二"), Err(AxUnavailable::WindowNotFound));
    }

    #[test]
    fn an_application_that_stops_answering_ends_the_read() {
        let server = FakeServer::default();
        let label = control(&server, 0, &[("AXRole", fake::text("AXStaticText")), ("AXValue", fake::text("标签"))]);
        let stuck = control(&server, 1, &[]);
        let after = control(&server, 2, &[]);
        let window = window(&server, "文档", &[&label, &stuck, &after]);
        let app = app(&server, &[&window]);
        server.stop_responding(&stuck);

        let snapshot = read(&server, &target(&app, "文档")).unwrap();
        assert_eq!(snapshot.truncations, [AxTruncation::Unresponsive]);
        assert_eq!(snapshot.text(), "文档\n标签");
        assert!(server.queries(&after).is_empty());

        server.stop_responding(&app);
        assert_eq!(read(&server, &target(&app, "文档")), Err(AxUnavailable::Unresponsive));
    }

    /// 没有授权时不能返回一棵看上去正常的空树。
    #[test]
    fn without_permission_nothing_is_asked() {
        let server = FakeServer::default();
        let app = app(&server, &[]);
        let source = WindowTree::new(&server, false);
        let capture = read_tree(&source, &target(&app, ""), &AxReadLimits::default());
        assert_eq!(capture, Err(AxUnavailable::NotTrusted));
        assert_eq!(server.query_count(), 0);
    }

    #[test]
    fn the_own_process_is_never_queried() {
        let own =
            AxTarget { window_id: 1, pid: std::process::id(), title: None, frame: WINDOW, visible_region: vec![] };
        let capture = SystemAccessibilityReader.read(&own, &AxReadLimits::default());
        assert_eq!(capture, Err(AxUnavailable::WindowNotFound));
    }

    #[test]
    fn editable_roles_include_search_fields_by_subrole() {
        assert_eq!(editable_role("AXTextField", None), Some(EditableRole::TextField));
        assert_eq!(editable_role("AXTextField", Some("AXSearchField")), Some(EditableRole::SearchField));
        assert_eq!(editable_role("AXTextArea", None), Some(EditableRole::TextArea));
        assert_eq!(editable_role("AXComboBox", None), Some(EditableRole::ComboBox));
        assert_eq!(editable_role("AXStaticText", None), None);
    }
}
