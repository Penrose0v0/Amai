//! 控件树、焦点与输入在真实桌面上的行为。需要已登录的桌面，所以缺省跳过；SSH 会话里没有桌面，结果无效。
//!
//! 在测试机上：`cargo test -p amai-node-platform --test win_system_desktop -- --ignored --test-threads 1`
#![cfg(windows)]

mod win_system_fixture;

use std::sync::mpsc::{Receiver, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use amai_node_core::capture::{AxSnapshot, AxUnavailable, EditableRole};
use amai_node_core::platform::{
    AccessibilityReader, AxReadLimits, EventCounterSource, FocusReading, FrontmostApp, FrontmostAppSource,
    IdleTimeSource, PowerSource, SecureInput, SecureInputDetector, SelectionSource, Subscription, SystemEventSource,
};
use amai_node_platform::windows::{
    SystemAccessibilityReader, SystemEventCounterSource, SystemFrontmostAppSource, SystemIdleTimeSource,
    SystemNotificationSource, SystemPowerSource, SystemSecureInputDetector, SystemSelectionSource,
};
use win_system_fixture::{Fixture, SECRET, Turn, bring_to_front, click, hold, point_in, press, pump, serve, wheel};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_WHEEL,
    VK_CONTROL, VK_ESCAPE, VK_LWIN, VK_MENU, VK_TAB,
};
use windows::Win32::UI::WindowsAndMessaging::{
    FindWindowW, GetClassNameW, GetForegroundWindow, SetCursorPos, SetForegroundWindow, WindowFromPoint,
};
use windows::core::w;

/// 合成应用自己：由 [`Fixture::open`] 启动。
#[test]
#[ignore = "started by the other tests"]
fn fixture_process() {
    serve();
}

fn read(reader: &SystemAccessibilityReader, fixture: &Fixture) -> Result<AxSnapshot, AxUnavailable> {
    reader.read(&fixture.target(), &AxReadLimits::default())
}

fn all_text(tree: &AxSnapshot) -> Vec<&str> {
    let fields = tree.nodes.iter().flat_map(|node| [&node.title, &node.value, &node.description]);
    fields.filter_map(|field| field.as_deref()).collect()
}

// MARK: 控件树

#[test]
#[ignore = "needs a signed-in desktop"]
fn a_tree_has_what_is_visible_and_no_passwords() {
    let _turn = Turn::take();
    let fixture = Fixture::open("Amai Test Controls");
    assert!(bring_to_front(fixture.window()));
    let tree = read(&SystemAccessibilityReader::default(), &fixture).expect("a control tree");
    let text = all_text(&tree);

    for expected in ["Synthetic label", "Synthetic value", "Synthetic button", "list row 0"] {
        assert!(text.contains(&expected), "missing {expected:?} in {text:?}");
    }
    assert!(text.iter().all(|text| !text.contains(SECRET)), "a password was read");
    assert_eq!(tree.secure_field_frames.len(), 2, "both password fields are located");
    assert!(!tree.has_unlocated_secure_field);
    // 换行一律是 LF。
    assert!(text.iter().all(|text| !text.contains('\r')));

    // 只有看得见的行：输入框、富文本框与列表都有几百行。
    for (first, hidden) in
        [("area line 0\narea line 1\n", "area line 400"), ("rich line 0\nrich line 1\n", "rich line 400")]
    {
        let area = text.iter().find(|text| text.starts_with(first)).unwrap_or_else(|| panic!("missing {first:?}"));
        assert!(!area.contains(hidden) && area.lines().count() < 40);
    }
    let rows = text.iter().filter(|text| text.starts_with("list row ")).count();
    assert!((10..40).contains(&rows), "{rows} rows");

    let editable = |role: EditableRole| tree.nodes.iter().filter(|node| node.editable == Some(role)).count();
    assert_eq!((editable(EditableRole::TextField), editable(EditableRole::TextArea)), (1, 2));
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn a_hung_window_fails_fast_and_others_still_read() {
    let _turn = Turn::take();
    let mut hung = Fixture::open("Amai Test Hung");
    let healthy = Fixture::open("Amai Test Healthy");
    let reader = SystemAccessibilityReader::default();
    let (hung_target, limits) = (hung.target(), AxReadLimits::default());
    hung.command("hang 4000");
    std::thread::sleep(Duration::from_millis(100));

    let started = Instant::now();
    assert_eq!(reader.read(&hung_target, &limits), Err(AxUnavailable::Unresponsive));
    assert!(started.elapsed() < Duration::from_millis(600), "took {:?}", started.elapsed());
    assert!(read(&reader, &healthy).is_ok());
    std::thread::sleep(Duration::from_millis(4200));
    // 恢复之后又读得到。
    assert!(read(&reader, &hung).is_ok());
}

// MARK: 安全输入

#[test]
#[ignore = "needs a signed-in desktop"]
fn secure_input_follows_the_focus() {
    let _turn = Turn::take();
    let mut fixture = Fixture::open("Amai Test Focus");
    assert!(bring_to_front(fixture.window()));
    let detector = SystemSecureInputDetector::default();
    let expected = [
        ("name", SecureInput::Inactive),
        ("secret", SecureInput::Active),
        ("rich", SecureInput::Inactive),
        ("rich secret", SecureInput::Active),
        ("button", SecureInput::Inactive),
        ("area", SecureInput::Inactive),
        ("secret", SecureInput::Active),
    ];
    for (control, expected) in expected {
        fixture.command(&format!("focus {control}"));
        assert_eq!(detector.secure_input(), expected, "{control}");
    }
    // 用键盘移到密码框：刚按过键的答案不能沿用。
    fixture.command("focus name");
    assert_eq!(detector.secure_input(), SecureInput::Inactive);
    // SAFETY: 只读查询。
    assert_eq!(unsafe { GetForegroundWindow() }, fixture.window());
    press(VK_TAB);
    std::thread::sleep(Duration::from_millis(50));
    let _ = detector.secure_input();
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn secure_input_is_cheap_while_nothing_happens_and_unknown_when_the_app_hangs() {
    let _turn = Turn::take();
    let mut fixture = Fixture::open("Amai Test Focus Cost");
    assert!(bring_to_front(fixture.window()));
    let detector = SystemSecureInputDetector::default();
    // 富文本框不是标准输入框，要问应用。
    fixture.command("focus rich");
    std::thread::sleep(Duration::from_millis(400));
    assert_eq!(detector.secure_input(), SecureInput::Inactive);
    let started = Instant::now();
    for _ in 0..200 {
        assert_eq!(detector.secure_input(), SecureInput::Inactive);
    }
    let each = started.elapsed() / 200;
    println!("secure input, nothing changed: {each:?}");
    assert!(each < Duration::from_millis(1), "took {each:?}");

    // 换一个新的检查者：没有之前的答案可用。
    fixture.command("hang 2500");
    std::thread::sleep(Duration::from_millis(100));
    let started = Instant::now();
    assert_eq!(SystemSecureInputDetector::default().secure_input(), SecureInput::Unknown);
    assert!(started.elapsed() < Duration::from_millis(600), "took {:?}", started.elapsed());
    std::thread::sleep(Duration::from_millis(2600));
}

// MARK: 选区

/// 不允许复制：这里的控件都读得出来，也不该动用户的剪贴板。
fn read_selection(source: &SystemSelectionSource, fixture: &Fixture) -> FocusReading {
    source.read(&FrontmostApp { name: None, app_id: None, pid: fixture.pid() }, false)
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn the_selection_is_read_where_the_focus_is() {
    let _turn = Turn::take();
    let mut fixture = Fixture::open("Amai Test Selection");
    assert!(bring_to_front(fixture.window()));
    let source = SystemSelectionSource::default();
    let expected = [
        ("select area 0 24", Some("area line 0\narea line 1")),
        ("select area 5 5", None),
        ("select rich 5 23", Some("line 0\nrich line 1")),
        ("select name 0 9", Some("Synthetic")),
        // 选区还留在输入框里，焦点已经不在了。
        ("focus button", None),
        ("select secret 0 5", None),
        ("select rich secret 0 5", None),
    ];
    for (command, expected) in expected {
        fixture.command(command);
        let reading = read_selection(&source, &fixture);
        assert_eq!(reading.selected_text.as_deref(), expected, "{command}");
        assert_eq!(reading.window_title.as_deref(), Some("Amai Test Selection"));
        assert!(!reading.selection_is_copied);
    }
}

/// 助手的面板打开之后，前台就是 Amai 自己了，而面板会定期重读。
#[test]
#[ignore = "needs a signed-in desktop"]
fn a_selection_stays_readable_after_the_app_left_the_front() {
    let _turn = Turn::take();
    let mut fixture = Fixture::open("Amai Test Selection");
    let other = Fixture::open("Amai Test In Front");
    let source = SystemSelectionSource::default();
    assert!(bring_to_front(fixture.window()));
    fixture.command("select area 0 11");
    assert_eq!(read_selection(&source, &fixture).selected_text.as_deref(), Some("area line 0"));

    assert!(bring_to_front(other.window()));
    assert_eq!(read_selection(&source, &fixture).selected_text.as_deref(), Some("area line 0"));
    // 没有在它还在前台时问过，就不知道焦点在哪里。
    let unknown = read_selection(&SystemSelectionSource::default(), &fixture);
    assert_eq!((unknown.window_title.as_deref(), unknown.selected_text), (Some("Amai Test Selection"), None));
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn a_hung_app_still_has_a_title() {
    let _turn = Turn::take();
    let mut fixture = Fixture::open("Amai Test Hung Selection");
    assert!(bring_to_front(fixture.window()));
    let source = SystemSelectionSource::default();
    fixture.command("select area 0 11");
    fixture.command("hang 3000");
    std::thread::sleep(Duration::from_millis(100));

    let started = Instant::now();
    let reading = read_selection(&source, &fixture);
    // 核心最多等 1.2 秒，超过就连标题也没有。
    assert!(started.elapsed() < Duration::from_millis(1100), "took {:?}", started.elapsed());
    assert_eq!((reading.window_title.as_deref(), reading.selected_text), (Some("Amai Test Hung Selection"), None));

    std::thread::sleep(Duration::from_millis(3200));
    assert_eq!(read_selection(&source, &fixture).selected_text.as_deref(), Some("area line 0"));
}

// MARK: 输入

#[test]
#[ignore = "needs a signed-in desktop"]
fn presses_clicks_and_scrolling_are_counted() {
    let _turn = Turn::take();
    let fixture = Fixture::open("Amai Test Input");
    assert!(bring_to_front(fixture.window()));
    let source = SystemEventCounterSource;
    source.sample();
    std::thread::sleep(Duration::from_millis(300));

    let spot = point_in(fixture.listed().frame, 700.0, 500.0);
    // SAFETY: 只在自己的窗口上点击与按键。
    unsafe {
        SetCursorPos(spot.x, spot.y).unwrap();
        assert_eq!(WindowFromPoint(spot), fixture.window());
        assert_eq!(GetForegroundWindow(), fixture.window());
    }
    std::thread::sleep(Duration::from_millis(300));
    let before = source.sample();
    assert_eq!(before.mouse_location.map(|at| (at.x as i32, at.y as i32)), Some((spot.x, spot.y)));
    press(VK_TAB);
    for flags in [MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP] {
        click(flags);
    }
    wheel(MOUSEEVENTF_WHEEL, -120);
    let input = Instant::now();
    pump(Duration::from_secs_f64(source.update_interval()));
    let after = source.sample();
    assert_eq!(after.key_down - before.key_down, 2, "down and up");
    assert_eq!(after.left_mouse_down - before.left_mouse_down, 1);
    assert_eq!(after.right_mouse_down - before.right_mouse_down, 1);
    assert_eq!(after.scroll_wheel - before.scroll_wheel, 1);

    let idle = SystemIdleTimeSource;
    let since = idle.seconds_since_last_input();
    assert!((since - input.elapsed().as_secs_f64()).abs() < 0.1, "{since}");
    let key = idle.seconds_since_last_key_down().expect("a key was pressed");
    assert!(key >= since && key < since + 0.5, "{key} {since}");
    std::thread::sleep(Duration::from_millis(300));
    let later = source.sample();
    assert_eq!((later.key_down, later.scroll_wheel), (after.key_down, after.scroll_wheel), "nothing is counted twice");

    // 每秒读 5 次。
    let started = Instant::now();
    (0..1000).for_each(|_| assert!(source.sample().key_down >= later.key_down));
    let cost = started.elapsed() / 1000;
    println!("one reading takes {cost:?}");
    assert!(cost < Duration::from_millis(1), "{cost:?}");
}

// MARK: 前台应用

struct Activations {
    source: SystemFrontmostAppSource,
    queue: Receiver<(FrontmostApp, Option<u32>)>,
    _subscription: Subscription,
}

impl Activations {
    fn follow() -> Self {
        let source = SystemFrontmostAppSource::default();
        let (send, queue) = channel();
        let send = Mutex::new(send);
        let reader = source.clone();
        let handler = move |app| {
            let _ = send.lock().unwrap().send((app, reader.focused_window()));
        };
        let subscription = source.on_activation(Arc::new(handler));
        Self { source, queue, _subscription: subscription }
    }

    /// 恰好通知了一次，是这个窗口。途中经过的测试自己的小窗口不算。
    #[track_caller]
    fn expect(&self, window: u32, pid: u32) {
        let next = || self.queue.recv_timeout(Duration::from_secs(2)).expect("an activation");
        let (app, focused) = std::iter::repeat_with(next).find(|(app, _)| app.pid != std::process::id()).unwrap();
        assert_eq!((app.pid, focused), (pid, Some(window)));
        self.expect_nothing();
        assert_eq!(self.source.frontmost_app(), Some(app));
    }

    #[track_caller]
    fn expect_nothing(&self) {
        let next = self.queue.recv_timeout(Duration::from_millis(500)).map(|(app, _)| app.app_id);
        assert!(next.is_err(), "an unexpected activation: {next:?}");
    }
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn switching_apps_and_windows_is_reported_once_each() {
    let _turn = Turn::take();
    let mut first = Fixture::open("Amai Test First");
    let second = Fixture::open("Amai Test Second");
    let activations = Activations::follow();
    assert!(bring_to_front(first.window()));
    activations.expect(first.id(), first.pid());
    let app = activations.source.frontmost_app().unwrap();
    let executable = std::env::current_exe().unwrap();
    assert_eq!(app.app_id.as_deref(), executable.file_name().unwrap().to_str());
    assert!(app.name.is_some_and(|name| !name.is_empty()));

    // 同一个应用的另一个窗口。
    let other = first.command("open Amai Test Other").parse::<isize>().unwrap() as u32;
    activations.expect(other, first.pid());
    first.command("activate");
    activations.expect(first.id(), first.pid());
    drop(second);
    activations.expect_nothing();
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn the_shell_never_becomes_the_frontmost_app() {
    let _turn = Turn::take();
    let first = Fixture::open("Amai Test First");
    let second = Fixture::open("Amai Test Second");
    assert!(bring_to_front(first.window()));
    assert!(bring_to_front(second.window()));
    let activations = Activations::follow();
    let is_second = |source: &SystemFrontmostAppSource| {
        source.focused_window() == Some(second.id())
            && source.frontmost_app().is_some_and(|app| app.pid == second.pid())
    };

    // 开始菜单。
    press(VK_LWIN);
    std::thread::sleep(Duration::from_millis(800));
    assert_eq!(front_class(), "Windows.UI.Core.CoreWindow", "the start menu is open");
    assert!(is_second(&activations.source));
    press(VK_ESCAPE);
    std::thread::sleep(Duration::from_millis(600));
    assert!(is_second(&activations.source));
    activations.expect_nothing();

    // 任务栏。前台归自己时才能指定下一个。
    // SAFETY: 只把焦点交给任务栏。
    unsafe {
        assert_eq!(GetForegroundWindow(), second.window());
        let taskbar = FindWindowW(w!("Shell_TrayWnd"), None).unwrap();
        press(VK_CONTROL);
        let _ = SetForegroundWindow(taskbar);
    }
    std::thread::sleep(Duration::from_millis(300));
    println!("after asking for the taskbar: {}", front_class());
    assert!(is_second(&activations.source));
    assert!(bring_to_front(second.window()));
    while activations.queue.recv_timeout(Duration::from_millis(500)).is_ok() {}

    // Alt+Tab：最近的两个窗口都是测试自己的。
    // SAFETY: 只读查询。
    assert_eq!(unsafe { GetForegroundWindow() }, second.window());
    hold(VK_MENU, || {
        press(VK_TAB);
        std::thread::sleep(Duration::from_millis(500));
        assert!(is_second(&activations.source), "{}", front_class());
        activations.expect_nothing();
    });
    activations.expect(first.id(), first.pid());
}

// MARK: 系统状态

#[test]
#[ignore = "needs a signed-in desktop"]
fn an_open_session_has_nothing_to_report() {
    let (send, events) = channel();
    let send = Mutex::new(send);
    let started = Instant::now();
    let subscription = SystemNotificationSource.subscribe(Arc::new(move |event| {
        let _ = send.lock().unwrap().send(event);
    }));
    println!("subscribed in {:?}", started.elapsed());
    // 含一次定时的查看。
    assert_eq!(events.recv_timeout(Duration::from_secs(7)).ok(), None);
    drop(subscription);

    SystemPowerSource.snapshot();
    let started = Instant::now();
    let power = SystemPowerSource.snapshot();
    println!("{power:?} in {:?}", started.elapsed());
}

fn front_class() -> String {
    let mut buffer = [0u16; 128];
    // SAFETY: 缓冲区长度由切片给出。
    let length = unsafe { GetClassNameW(GetForegroundWindow(), &mut buffer) };
    String::from_utf16_lossy(&buffer[..length as usize])
}
