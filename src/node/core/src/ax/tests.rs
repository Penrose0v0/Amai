use std::cell::RefCell;

use super::*;

/// 写在测试里的一棵树。
#[derive(Clone, Default)]
struct Fake {
    role: &'static str,
    text: Option<&'static str>,
    frame: Option<Rect>,
    secure: bool,
    clips: bool,
    children: Vec<Fake>,
}

#[derive(Default)]
struct FakeTree {
    root: Fake,
    contents_read: RefCell<Vec<&'static str>>,
}

impl AxTreeSource for FakeTree {
    type Element = Fake;

    fn is_trusted(&self) -> bool {
        true
    }

    fn window(&self, _: &AxTarget) -> AxFetch<Option<Fake>> {
        AxFetch::Value(Some(self.root.clone()))
    }

    fn structure(&self, element: &Fake) -> AxFetch<AxStructure<Fake>> {
        AxFetch::Value(AxStructure {
            platform_role: element.role.to_owned(),
            editable: None,
            is_secure: element.secure,
            clips_children: element.clips,
            frame: element.frame,
            children: element.children.clone(),
            visible_rows: None,
            is_focused: false,
        })
    }

    fn content(&self, element: &Fake, _: &AxStructure<Fake>) -> AxFetch<AxContent> {
        self.contents_read.borrow_mut().push(element.role);
        AxFetch::Value(AxContent { value: element.text.map(str::to_owned), ..Default::default() })
    }
}

const WINDOW: Rect = Rect::new(0.0, 0.0, 400.0, 300.0);

fn target() -> AxTarget {
    AxTarget { window_id: 1, pid: 1, title: None, frame: WINDOW, visible_region: vec![WINDOW] }
}

fn text(value: &'static str, frame: Rect) -> Fake {
    Fake { role: "text", text: Some(value), frame: Some(frame), ..Default::default() }
}

fn window(children: Vec<Fake>) -> FakeTree {
    FakeTree {
        root: Fake { role: "window", frame: Some(WINDOW), children, ..Default::default() },
        ..Default::default()
    }
}

#[test]
fn password_fields_are_located_but_never_read() {
    let field = Rect::new(10.0, 10.0, 100.0, 20.0);
    let inside = text("hunter2", field);
    let tree = window(vec![Fake {
        role: "secure",
        frame: Some(field),
        secure: true,
        children: vec![inside],
        ..Default::default()
    }]);
    let snapshot = read_tree(&tree, &target(), &AxReadLimits::default()).unwrap();
    assert_eq!(snapshot.secure_field_frames, vec![field]);
    assert!(!snapshot.has_unlocated_secure_field);
    assert_eq!(*tree.contents_read.borrow(), vec!["window"]);
    assert!(!snapshot.text().contains("hunter2"));
}

#[test]
fn a_password_field_without_a_position_is_flagged() {
    let tree = window(vec![Fake { role: "secure", secure: true, ..Default::default() }]);
    let snapshot = read_tree(&tree, &target(), &AxReadLimits::default()).unwrap();
    assert!(snapshot.has_unlocated_secure_field);
}

#[test]
fn content_scrolled_out_of_a_scroll_area_stays_out() {
    let area = Rect::new(0.0, 0.0, 400.0, 100.0);
    let tree = window(vec![Fake {
        role: "scroll",
        frame: Some(area),
        clips: true,
        children: vec![
            text("visible", Rect::new(0.0, 50.0, 100.0, 20.0)),
            text("scrolled out", Rect::new(0.0, 150.0, 100.0, 20.0)),
        ],
        ..Default::default()
    }]);
    let snapshot = read_tree(&tree, &target(), &AxReadLimits::default()).unwrap();
    assert_eq!(snapshot.text(), "visible");
}
