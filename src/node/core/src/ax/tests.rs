use std::cell::{Cell, RefCell};

use super::*;

// MARK: 假的控件树

/// 写在测试里的一棵树。
#[derive(Clone, Default)]
struct Node {
    role: &'static str,
    editable: Option<EditableRole>,
    title: Option<String>,
    value: Option<String>,
    description: Option<String>,
    frame: Option<Rect>,
    is_secure: bool,
    clips: bool,
    is_focused: bool,
    answer: Answer,
    /// 报告为"可见的行"的是最前面的这么多个子元素。
    visible_rows: Option<usize>,
    children: Vec<Node>,
}

#[derive(Clone, Copy, Default, PartialEq)]
enum Answer {
    #[default]
    Normal,
    Failed,
    Broken,
    Unresponsive,
}

/// 记录每一次调用：据此确认密码框的内容没有被读过、跳过的子树没有被访问。
struct Tree {
    is_trusted: bool,
    window: AxFetch<Option<Node>>,
    /// 每读一个元素用掉的时间。
    delay: Duration,
    structures_read: Cell<u32>,
    contents_read: RefCell<Vec<&'static str>>,
}

impl<'a> AxTreeSource for &'a Tree {
    type Element = &'a Node;

    fn is_trusted(&self) -> bool {
        self.is_trusted
    }

    fn window(&self, _: &AxTarget) -> AxFetch<Option<&'a Node>> {
        match &self.window {
            AxFetch::Value(window) => AxFetch::Value(window.as_ref()),
            AxFetch::Failed => AxFetch::Failed,
            AxFetch::Broken => AxFetch::Broken,
            AxFetch::Unresponsive => AxFetch::Unresponsive,
        }
    }

    fn structure(&self, element: &&'a Node) -> AxFetch<AxStructure<&'a Node>> {
        self.structures_read.set(self.structures_read.get() + 1);
        std::thread::sleep(self.delay);
        match element.answer {
            Answer::Normal => AxFetch::Value(AxStructure {
                platform_role: element.role.to_owned(),
                editable: element.editable,
                is_secure: element.is_secure,
                clips_children: element.clips,
                frame: element.frame,
                children: element.children.iter().collect(),
                visible_rows: element.visible_rows.map(|count| element.children.iter().take(count).collect()),
                is_focused: element.is_focused,
            }),
            Answer::Failed => AxFetch::Failed,
            Answer::Broken => AxFetch::Broken,
            Answer::Unresponsive => AxFetch::Unresponsive,
        }
    }

    fn content(&self, element: &&'a Node, _: &AxStructure<&'a Node>) -> AxFetch<AxContent> {
        self.contents_read.borrow_mut().push(element.role);
        AxFetch::Value(AxContent {
            title: element.title.clone(),
            value: element.value.clone(),
            description: element.description.clone(),
        })
    }
}

const WINDOW: Rect = Rect::new(100.0, 100.0, 600.0, 400.0);

fn at(x: f64, y: f64) -> Rect {
    Rect::new(x, y, 200.0, 20.0)
}

fn text(value: impl Into<String>, frame: impl Into<Option<Rect>>) -> Node {
    Node { role: "text", value: Some(value.into()), frame: frame.into(), ..Node::default() }
}

fn group(frame: impl Into<Option<Rect>>, children: Vec<Node>) -> Node {
    Node { role: "group", frame: frame.into(), children, ..Node::default() }
}

fn password(frame: impl Into<Option<Rect>>) -> Node {
    Node {
        role: "password",
        title: Some("Password".into()),
        description: Some("hunter2 hint".into()),
        is_secure: true,
        children: vec![text("•••••••", at(200.0, 300.0))],
        ..text("hunter2", frame)
    }
}

/// 标题是 Inbox 的窗口。
fn window(children: Vec<Node>) -> Tree {
    let window = Node { role: "window", title: Some("Inbox".into()), ..group(WINDOW, children) };
    Tree {
        is_trusted: true,
        window: AxFetch::Value(Some(window)),
        delay: Duration::ZERO,
        structures_read: Cell::default(),
        contents_read: RefCell::default(),
    }
}

fn read_with(tree: &Tree, limits: AxReadLimits, visible_region: Vec<Rect>) -> AxCapture {
    let target = AxTarget { window_id: 1, pid: 1, title: None, frame: WINDOW, visible_region };
    read_tree(&tree, &target, &limits)
}

fn read_within(tree: &Tree, limits: AxReadLimits) -> AxSnapshot {
    read_with(tree, limits, vec![WINDOW]).unwrap()
}

fn read(tree: &Tree) -> AxSnapshot {
    read_within(tree, AxReadLimits::default())
}

/// 各个节点的正文，从前到后。
fn values(snapshot: &AxSnapshot) -> Vec<&str> {
    snapshot.nodes.iter().filter_map(|node| node.value.as_deref()).collect()
}

// MARK: 遍历

#[test]
fn the_whole_tree_is_read_in_document_order() {
    let reply = Node {
        role: "button",
        title: Some("Reply".into()),
        description: Some("Reply to sender".into()),
        frame: Some(Rect::new(110.0, 105.0, 60.0, 30.0)),
        ..Node::default()
    };
    let draft = Node {
        role: "area",
        editable: Some(EditableRole::TextArea),
        is_focused: true,
        ..text("draft", at(120.0, 450.0))
    };
    let tree = window(vec![
        group(Rect::new(100.0, 100.0, 600.0, 40.0), vec![reply]),
        group(Rect::new(100.0, 140.0, 600.0, 360.0), vec![text("Hello", at(120.0, 150.0)), draft]),
    ]);
    let snapshot = read(&tree);
    let shape: Vec<_> =
        snapshot.nodes.iter().map(|node| (node.platform_role.as_str(), node.depth, node.child_count)).collect();
    assert_eq!(
        shape,
        [("window", 0, 2), ("group", 1, 1), ("button", 2, 0), ("group", 1, 2), ("text", 2, 0), ("area", 2, 0)]
    );
    assert_eq!(snapshot.text(), "Inbox\nReply\nReply to sender\nHello\ndraft");
    assert_eq!(snapshot.nodes[4].frame, Some(at(120.0, 150.0)));
    let focused: Vec<_> = snapshot.nodes.iter().filter(|node| node.is_focused).map(|node| node.editable).collect();
    assert_eq!(focused, [Some(EditableRole::TextArea)]);
    assert_eq!((snapshot.visited_count, &snapshot.truncations[..]), (6, &[][..]));
    assert!(snapshot.secure_field_frames.is_empty() && !snapshot.has_unlocated_secure_field);
}

#[test]
fn password_fields_are_located_but_never_read() {
    let field = Rect::new(200.0, 300.0, 240.0, 28.0);
    let tree = window(vec![text("alice", at(200.0, 260.0)), password(field), password(at(200.0, 900.0))]);
    let snapshot = read(&tree);
    // 滚到窗口外面的不在画面里，不必遮挡。
    assert_eq!(snapshot.secure_field_frames, [field]);
    assert!(!snapshot.has_unlocated_secure_field);
    // 没有读过任何密码框的文字，也没有进入它的子元素。
    assert_eq!((&tree.contents_read.borrow()[..], tree.structures_read.get()), (&["window", "text"][..], 4));
    let node = &snapshot.nodes[2];
    assert_eq!((node.platform_role.as_str(), node.frame, node.child_count), ("password", Some(field), 0));
    assert_eq!((&node.title, &node.value, &node.description), (&None, &None, &None));
    assert_eq!(snapshot.text(), "Inbox\nalice");
}

/// 不知道在哪里，就没有办法在图像上遮挡：如实标出来，由下游决定不保存图像。
#[test]
fn a_password_field_without_a_position_is_flagged() {
    for frame in [None, Some(Rect::new(200.0, 300.0, 0.0, 0.0))] {
        let tree = window(vec![password(frame)]);
        let snapshot = read(&tree);
        assert!(snapshot.has_unlocated_secure_field && snapshot.secure_field_frames.is_empty());
        assert_eq!((snapshot.text(), &tree.contents_read.borrow()[..]), ("Inbox".to_owned(), &["window"][..]));
    }
}

#[test]
fn only_what_is_visible_is_kept() {
    let tree = window(vec![group(
        WINDOW,
        vec![
            text("visible", at(120.0, 150.0)),
            // 滚到窗口下面去了：整棵跳过，不逐个去问。
            group(Rect::new(100.0, 600.0, 600.0, 2000.0), vec![text("below", at(120.0, 700.0)); 2]),
            // 没有位置的包装元素：自己不保留，子元素照看。
            group(None, vec![text("inside a wrapper", at(120.0, 200.0)), text("off-screen", at(120.0, 900.0))]),
            text("no size", Rect::new(120.0, 220.0, 0.0, 0.0)),
            text("under another window", Rect::new(520.0, 420.0, 150.0, 20.0)),
        ],
    )]);
    let visible = vec![Rect::new(100.0, 100.0, 600.0, 300.0), Rect::new(100.0, 400.0, 400.0, 100.0)];
    let snapshot = read_with(&tree, AxReadLimits::default(), visible).unwrap();
    assert_eq!(values(&snapshot), ["visible", "inside a wrapper"]);
    assert_eq!((snapshot.nodes.len(), snapshot.visited_count, tree.structures_read.get()), (4, 9, 9));
    assert_eq!(tree.contents_read.borrow().len(), 4);
    assert!(!snapshot.is_truncated());
}

/// 滚动区域里滚走的内容仍可能落在窗口范围内，盖在工具栏或别的面板的位置上。
#[test]
fn content_scrolled_out_of_a_scroll_area_stays_out() {
    let page = Node {
        clips: true,
        ..group(
            Rect::new(100.0, 0.0, 600.0, 3000.0),
            vec![
                text("under the toolbar", at(120.0, 105.0)),
                text("in view", at(120.0, 200.0)),
                text("below the pane", at(120.0, 420.0)),
            ],
        )
    };
    let tree = window(vec![
        text("toolbar", at(110.0, 110.0)),
        Node { clips: true, ..group(Rect::new(100.0, 140.0, 600.0, 200.0), vec![page]) },
        group(Rect::new(100.0, 340.0, 600.0, 160.0), vec![text("other pane", at(120.0, 430.0))]),
    ]);
    assert_eq!(values(&read(&tree)), ["toolbar", "in view", "other pane"]);
}

#[test]
fn tables_are_walked_through_their_visible_rows() {
    let row = |index: u32| text(format!("row {index}"), at(110.0, 140.0 + f64::from(index) * 20.0));
    let table = |visible_rows| Node {
        visible_rows: Some(visible_rows),
        ..group(Rect::new(100.0, 140.0, 600.0, 360.0), (0..200).map(row).collect())
    };
    let tree = window(vec![table(18)]);
    let snapshot = read(&tree);
    assert_eq!(values(&snapshot), (0..18).map(|index| format!("row {index}")).collect::<Vec<_>>());
    // 窗口、表格与 18 行：屏幕外的一行都没问。
    assert_eq!((tree.structures_read.get(), snapshot.nodes[1].child_count), (20, 200));
    // 报告了这个能力却说一行都没有：照常看子元素。
    assert_eq!(values(&read(&window(vec![table(0)]))).len(), 18);
}

// MARK: 上限

#[test]
fn every_limit_stops_the_read_and_is_reported() {
    let lines = |count: u32| window((0..count).map(|index| text(format!("line {index}"), at(120.0, 150.0))).collect());
    let tree = lines(50);
    let snapshot = read_within(&tree, AxReadLimits { max_nodes: 10, ..Default::default() });
    assert_eq!((snapshot.nodes.len(), &snapshot.truncations[..]), (10, &[AxTruncation::NodeLimit][..]));
    assert_eq!((values(&snapshot).last(), tree.structures_read.get()), (Some(&"line 8"), 10));

    // 没有报告可见行的长列表：几乎什么都留不下，询问位置的次数也要有上限。
    let tree = window((0..500).map(|index| text("off-screen", at(120.0, 5000.0 + f64::from(index)))).collect());
    let snapshot = read_within(&tree, AxReadLimits { max_visited: 100, ..Default::default() });
    assert_eq!((snapshot.nodes.len(), snapshot.visited_count, tree.structures_read.get()), (1, 100, 100));
    assert_eq!(snapshot.truncations, [AxTruncation::NodeLimit]);

    let tree = Tree { delay: Duration::from_millis(1), ..lines(200) };
    let snapshot = read_within(&tree, AxReadLimits { time_limit: Duration::from_millis(20), ..Default::default() });
    assert_eq!(snapshot.truncations, [AxTruncation::TimeLimit]);
    assert!((1..200).contains(&snapshot.nodes.len()) && snapshot.elapsed_ms >= 20);

    let nested = (0..10).fold(text("bottom", at(120.0, 150.0)), |inner, _| group(WINDOW, vec![inner]));
    let snapshot = read_within(&window(vec![nested]), AxReadLimits { max_depth: 4, ..Default::default() });
    assert_eq!(snapshot.nodes.iter().map(|node| node.depth).collect::<Vec<_>>(), [0, 1, 2, 3, 4]);
    assert_eq!((snapshot.truncations.as_slice(), snapshot.text()), (&[AxTruncation::DepthLimit][..], "Inbox".into()));
}

#[test]
fn text_is_counted_in_characters_as_people_see_them() {
    // 一家人的表情是一个字，由几个码位组成，不能从中间截断。
    let family = "👨‍👩‍👧";
    let long = Node { frame: Some(Rect::new(100.0, 140.0, 600.0, 300.0)), ..text(family.repeat(500), None) };
    let tree = window(vec![long, text("after", at(120.0, 460.0))]);
    let snapshot = read_within(&tree, AxReadLimits { max_text_length: 100, ..Default::default() });
    assert_eq!(values(&snapshot), [family.repeat(100).as_str(), "after"]);
    assert_eq!(snapshot.truncations, [AxTruncation::TextLimit]);
    // 总量到了就停；恰好到单段上限的不算截断。
    let limits = AxReadLimits { max_text_length: 500, max_total_text_length: 200, ..Default::default() };
    let snapshot = read_within(&tree, limits);
    assert_eq!(values(&snapshot), [family.repeat(500).as_str()]);
    assert_eq!(snapshot.truncations, [AxTruncation::TextLimit]);
    let snapshot = read_within(&tree, AxReadLimits { max_text_length: 500, ..Default::default() });
    assert!(!snapshot.is_truncated());
}

// MARK: 读不到

#[test]
fn an_unreadable_window_is_reported_with_its_reason() {
    let read = |tree: &Tree| read_with(tree, AxReadLimits::default(), vec![WINDOW]).unwrap_err();
    let tree = Tree { is_trusted: false, ..window(vec![]) };
    assert_eq!((read(&tree), tree.structures_read.get()), (AxUnavailable::NotTrusted, 0));
    for (answer, reason) in [
        (AxFetch::Unresponsive, AxUnavailable::Unresponsive),
        (AxFetch::Failed, AxUnavailable::WindowNotFound),
        (AxFetch::Broken, AxUnavailable::WindowNotFound),
        (AxFetch::Value(None), AxUnavailable::WindowNotFound),
        // 窗口本身不回应：什么都没有读到。
        (AxFetch::Value(Some(Node { answer: Answer::Unresponsive, ..Node::default() })), AxUnavailable::Unresponsive),
    ] {
        assert_eq!(read(&Tree { window: answer, ..window(vec![]) }), reason);
    }
}

/// 里面可能有密码框：读到的照样用，但不能当作整个窗口都检查过。
#[test]
fn an_element_that_exists_but_cannot_be_read_makes_the_tree_incomplete() {
    let line = |value: &str, y| text(value, at(120.0, y));
    let unreadable = |answer| Node { answer, ..line("hidden", 170.0) };
    for (answer, truncations) in [(Answer::Failed, vec![]), (Answer::Broken, vec![AxTruncation::Unreadable])] {
        let tree = window(vec![line("one", 150.0), unreadable(answer), line("two", 190.0)]);
        let snapshot = read_within(&tree, AxReadLimits::default());
        assert_eq!(values(&snapshot), ["one", "two"]);
        assert_eq!(snapshot.truncations, truncations);
    }
}

#[test]
fn an_app_that_stops_answering_midway_leaves_what_was_read() {
    let line = |value: &str, y| text(value, at(120.0, y));
    let tree = window(vec![
        line("one", 150.0),
        Node { answer: Answer::Failed, ..line("broken", 170.0) },
        line("two", 190.0),
        Node { answer: Answer::Unresponsive, ..line("hung", 210.0) },
        line("never reached", 230.0),
    ]);
    let snapshot = read(&tree);
    assert_eq!((values(&snapshot), tree.structures_read.get()), (vec!["one", "two"], 5));
    assert_eq!(snapshot.truncations, [AxTruncation::Unresponsive]);
}

// MARK: 窗口对应

#[test]
fn windows_are_matched_by_position_and_told_apart_by_title() {
    let inset = |by: f64| Rect::new(WINDOW.x + by, WINDOW.y + by, WINDOW.width - 2.0 * by, WINDOW.height - 2.0 * by);
    let elsewhere = Rect { x: WINDOW.x + 300.0, ..WINDOW };
    let find = |title: Option<&str>, candidates: &[(&str, Option<Rect>)]| {
        let candidates: Vec<_> = candidates
            .iter()
            .map(|(title, frame)| (Some((*title).to_owned()).filter(|title| title != "-"), *frame))
            .collect();
        match_window(title, &WINDOW, &candidates)
    };
    let inbox = Some("Inbox");
    // 位置一致的只有一个：标题不同也认（两边的写法可能不同），允许一两个点的误差。
    assert_eq!(find(inbox, &[("Other", Some(WINDOW)), ("Inbox", Some(elsewhere))]), Some(0));
    assert_eq!(find(None, &[("-", Some(inset(1.0)))]), Some(0));
    // 几个叠在同一位置：看标题，仍分不清就放弃。
    let tabs = [("Drafts", Some(WINDOW)), ("Inbox", Some(WINDOW)), ("Inbox", Some(elsewhere))];
    assert_eq!(find(inbox, &tabs), Some(1));
    assert_eq!(find(inbox, &[tabs[0], tabs[1], tabs[1]]), None);
    assert_eq!(find(None, &tabs[..2]), None);
    // 窗口动过，或者是别的窗口。
    assert_eq!(find(inbox, &[("Inbox", Some(elsewhere))]), None);
    assert_eq!(find(inbox, &[("Inbox", None)]), None);
    assert_eq!(find(inbox, &[]), None);
    // 窗口带看不见的边框，两边报告的范围略有不同：标题相同且大体重合才认。
    assert_eq!(find(inbox, &[("Inbox", Some(inset(8.0)))]), Some(0));
    assert_eq!(find(inbox, &[("Inbox", Some(inset(40.0)))]), None);
    assert_eq!(find(inbox, &[("Other", Some(inset(8.0)))]), None);
    assert_eq!(find(None, &[("-", Some(inset(8.0)))]), None);
    assert_eq!(find(Some(""), &[("", Some(inset(8.0)))]), None);
}

// MARK: 预算

const SECOND: u64 = 1_000_000_000;

fn read_in(elapsed_ms: u32) -> AxCapture {
    Ok(AxSnapshot { elapsed_ms, ..AxSnapshot::default() })
}

/// 非焦点窗口两次读取之间的秒数。
fn interval(budget: &AxBudget, app: &str) -> u64 {
    budget.minimum_interval(app, false).as_secs()
}

#[test]
fn slower_apps_wait_longer_between_reads() {
    let mut budget = AxBudget::default();
    assert!(budget.allows("new", 0, false));
    for (app, elapsed, seconds) in [("fast", 40, 0), ("medium", 41, 3), ("slow", 200, 15), ("slowest", 241, 60)] {
        budget.record(app, &read_in(elapsed), 10 * SECOND);
        assert_eq!(interval(&budget, app), seconds, "{app}");
        let again = (10 + seconds) * SECOND;
        assert!(budget.allows(app, again, false) && (seconds == 0 || !budget.allows(app, again - 1, false)), "{app}");
    }
    // 同一个应用的窗口共用一份，别的应用不受影响。
    assert!(!budget.allows("slow", 11 * SECOND, false) && budget.allows("other", 11 * SECOND, false));
    assert_eq!(AxBudget::key(Some("com.Example.App"), 7), AxBudget::key(Some("com.example.app"), 8));
    assert_ne!(AxBudget::key(None, 7), AxBudget::key(None, 8));
}

#[test]
fn one_slow_read_does_not_demote_a_fast_app() {
    let mut budget = AxBudget::default();
    [10, 12, 300, 11, 9].iter().for_each(|elapsed| budget.record("app", &read_in(*elapsed), 0));
    assert_eq!(interval(&budget, "app"), 0);
    // 只看最近 8 次：变慢之后会降档，变快之后会回来。
    (0..8).for_each(|_| budget.record("app", &read_in(200), 0));
    assert_eq!(interval(&budget, "app"), 15);
    (0..8).for_each(|_| budget.record("app", &read_in(10), 0));
    assert_eq!((interval(&budget, "app"), budget.median_ms("app")), (0, Some(10)));
}

#[test]
fn a_read_cut_short_by_time_counts_as_the_slowest() {
    let mut budget = AxBudget::default();
    let cut = |reason| Ok(AxSnapshot { truncations: vec![reason], elapsed_ms: 30, ..AxSnapshot::default() });
    for (app, capture) in [
        ("time limit", cut(AxTruncation::TimeLimit)),
        ("silent midway", cut(AxTruncation::Unresponsive)),
        ("silent", Err(AxUnavailable::Unresponsive)),
        ("timed out", Err(AxUnavailable::TimedOut)),
    ] {
        budget.record(app, &capture, 0);
        assert_eq!(interval(&budget, app), 60, "{app}");
    }
    // 节点数到了上限不算慢；没有读到树的不算一次读取。
    budget.record("big", &cut(AxTruncation::NodeLimit), 0);
    assert_eq!(interval(&budget, "big"), 0);
    for reason in [AxUnavailable::WindowNotFound, AxUnavailable::NotTrusted] {
        budget.record("unread", &Err(reason), 0);
        assert_eq!(budget.median_ms("unread"), None);
    }
}

#[test]
fn the_focused_window_waits_at_most_a_few_seconds() {
    let mut budget = AxBudget::default();
    budget.record("slow", &read_in(200), 10 * SECOND);
    assert!(!budget.allows("slow", 13 * SECOND - 1, true) && budget.allows("slow", 13 * SECOND, true));
    assert!(!budget.allows("slow", 13 * SECOND, false));
    // 本来就更快的不变；多数读取撞到时限的应用，焦点窗口也按所在档位。
    for (app, elapsed, seconds) in [("fast", 12, 0), ("medium", 90, 3), ("edge", 250, 3), ("huge", 251, 60)] {
        budget.record(app, &read_in(elapsed), 0);
        assert_eq!(budget.minimum_interval(app, true).as_secs(), seconds, "{app}");
    }
    let configuration = AxBudgetConfiguration {
        focused_maximum_interval: Duration::from_secs(8),
        focused_slow_above_ms: 500,
        ..Default::default()
    };
    let mut budget = AxBudget::new(configuration);
    budget.record("huge", &read_in(400), 0);
    assert_eq!((budget.minimum_interval("huge", true).as_secs(), interval(&budget, "huge")), (8, 60));
}

#[test]
fn only_so_many_apps_are_remembered() {
    let mut budget = AxBudget::new(AxBudgetConfiguration { max_apps: 4, ..Default::default() });
    for index in 0..100u32 {
        budget.record(&format!("app {index}"), &read_in(400), u64::from(index) * SECOND);
    }
    assert_eq!(budget.apps.len(), 4);
    assert_eq!((budget.median_ms("app 0"), budget.median_ms("app 99")), (None, Some(400)));
}
