//! 操作电脑的输入在真实桌面上的行为：点击、滚动、文字与按键都发到测试自己打开的窗口里。需要已登录、没有锁的桌面，
//! 所以缺省跳过；会移动鼠标，运行时不要用这台电脑。
//!
//! 在测试机上：`cargo test -p amai-node-platform --test win_control_desktop -- --ignored --test-threads 1`
#![cfg(windows)]

mod win_system_fixture;

use std::cell::Cell;
use std::time::Duration;

use amai_node_core::control::keys::{KeyStroke, NamedKey, TypingStep};
use amai_node_core::geometry::Point;
use amai_node_core::platform::{
    InputError, InputPoster, InstalledApp, MouseButton, OpenTarget, SessionLock, WindowListSource, Workspace,
};
use amai_node_platform::windows::control::{SystemInputPoster, SystemSessionLock, SystemWorkspace};
use amai_node_platform::windows::windows::DesktopWindows;
use win_system_fixture::{Fixture, Turn, bring_to_front, pump, serve};
use windows::Win32::Foundation::{HWND, POINT};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, GWL_EXSTYLE, GetCursorPos, GetWindowLongPtrW, HWND_TOPMOST, SW_SHOWNOACTIVATE,
    SWP_NOACTIVATE, SWP_NOSIZE, SetWindowLongPtrW, SetWindowPos, ShowWindow, WINDOW_STYLE, WS_EX_LAYERED,
    WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
};
use windows::core::w;

/// 等应用处理完收到的输入。
const SETTLE: Duration = Duration::from_millis(300);

/// 合成应用自己：由 [`Fixture::open`] 启动。
#[test]
#[ignore = "started by the other tests"]
fn fixture_process() {
    serve();
}

/// 控件中间的位置。
fn middle(fixture: &mut Fixture, control: &str) -> Point {
    let place: Vec<f64> =
        fixture.command(&format!("place {control}")).split(' ').map(|edge| edge.parse().unwrap()).collect();
    Point::new(((place[0] + place[2]) / 2.0).floor(), ((place[1] + place[3]) / 2.0).floor())
}

fn text(fixture: &mut Fixture, control: &str) -> String {
    pump(SETTLE);
    fixture.command(&format!("text {control}"))
}

fn pointer() -> (i32, i32) {
    let mut at = POINT::default();
    // SAFETY: 输出指针有效。
    unsafe { GetCursorPos(&mut at) }.unwrap();
    (at.x, at.y)
}

fn type_into(fixture: &Fixture, typed: &str) -> Result<(), InputError> {
    SystemInputPoster.type_text(fixture.pid(), &[TypingStep::Text(typed.into())], &|| true)
}

fn press(fixture: &Fixture, stroke: &str) -> Result<(), InputError> {
    SystemInputPoster.press(fixture.pid(), &KeyStroke::parse(stroke).unwrap())
}

/// 合成应用用的是老式的编辑框，不认 Ctrl+A。
fn select_all(fixture: &Fixture) {
    press(fixture, "ctrl+home").unwrap();
    press(fixture, "ctrl+shift+end").unwrap();
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn clicks_land_where_they_were_meant_on_every_display() {
    let _turn = Turn::take();
    assert!(!SystemSessionLock.is_locked());
    let mut fixture = Fixture::open("Amai Control Clicks");
    let displays = DesktopWindows::new().snapshot().unwrap().displays;
    for (index, display) in displays.iter().enumerate() {
        let (x, y) = (display.bounds.x as i32 + 40, display.bounds.y as i32 + 40);
        // SAFETY: 测试自己打开的窗口。
        unsafe { SetWindowPos(fixture.window(), Some(HWND_TOPMOST), x, y, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE) }.unwrap();
        pump(SETTLE);
        let at = middle(&mut fixture, "name");
        // 点击让窗口来到前台；双击选中一个词，之后输入的换掉它。
        SystemInputPoster.click(at, MouseButton::Left, 1).unwrap();
        assert_eq!(pointer(), (at.x as i32, at.y as i32), "display {index}");
        pump(SETTLE);
        select_all(&fixture);
        type_into(&fixture, "word").unwrap();
        let start = Point::new(at.x - 140.0, at.y);
        // 离开上一次点击的位置与时间，不会连成三击。
        pump(Duration::from_millis(700));
        SystemInputPoster.click(start, MouseButton::Left, 2).unwrap();
        type_into(&fixture, &format!("display {index}")).unwrap();
        assert_eq!(text(&mut fixture, "name"), format!("display {index}"));
    }
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn text_and_keys_go_to_the_window_in_front() {
    let _turn = Turn::take();
    let mut fixture = Fixture::open("Amai Control Keys");
    assert!(bring_to_front(fixture.window()));
    fixture.command("focus area");
    select_all(&fixture);
    let typed =
        [TypingStep::Text("你好 👋 a\"b".into()), TypingStep::Key(NamedKey::Return), TypingStep::Text("end".into())];
    SystemInputPoster.type_text(fixture.pid(), &typed, &|| true).unwrap();
    assert_eq!(text(&mut fixture, "area"), "你好 👋 a\"b|end");
    // 光标在末尾：往左一格，再删掉前面的一个。
    press(&fixture, "left").unwrap();
    press(&fixture, "backspace").unwrap();
    press(&fixture, "shift+home").unwrap();
    press(&fixture, "delete").unwrap();
    assert_eq!(text(&mut fixture, "area"), "你好 👋 a\"b|d");

    // 中途停下来，已经输入的留着。
    let left = Cell::new(2);
    let may_continue = || left.replace(left.get() - 1) > 0;
    let steps = ["1", "2", "3"].map(|step| TypingStep::Text(step.into()));
    let stopped = SystemInputPoster.type_text(fixture.pid(), &steps, &may_continue);
    assert_eq!(stopped, Err(InputError::Interrupted));
    assert_eq!(text(&mut fixture, "area"), "你好 👋 a\"b|12d");

    // 前台不是说好的那个应用：什么都不输入。
    let other = Fixture::open("Amai Control Other");
    assert_eq!(type_into(&other, "x"), Err(InputError::Elsewhere));
    assert_eq!(press(&other, "ctrl+a"), Err(InputError::Elsewhere));
    assert_eq!(press(&fixture, "ctrl+好"), Err(InputError::NoSuchKey));
    assert_eq!(text(&mut fixture, "area"), "你好 👋 a\"b|12d");
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn scrolling_moves_what_is_under_the_pointer() {
    let _turn = Turn::take();
    let mut fixture = Fixture::open("Amai Control Scroll");
    assert!(bring_to_front(fixture.window()));
    let at = middle(&mut fixture, "area");
    let mut top = |down: i32| {
        SystemInputPoster.scroll(at, 0, down).unwrap();
        pump(SETTLE);
        fixture.command("top area").parse::<i32>().unwrap()
    };
    let scrolled = top(12);
    assert!((12..=24).contains(&scrolled), "{scrolled}");
    assert_eq!(top(-100), 0);
}

/// 盖在合成应用上面的、属于测试程序自己的窗口：代表 Amai 的窗口。
struct Cover(HWND);

impl Cover {
    fn over(at: Point) -> Self {
        /// 没有它，静态控件会把点击让给下面的窗口。
        const SS_NOTIFY: u32 = 0x100;
        const SIDE: i32 = 120;
        let (x, y) = (at.x as i32 - SIDE / 2, at.y as i32 - SIDE / 2);
        // SAFETY: 窗口在这条线程上创建、收发消息、销毁。
        let window = unsafe {
            let style = WS_POPUP | WINDOW_STYLE(SS_NOTIFY);
            let above = WS_EX_TOPMOST | WS_EX_TOOLWINDOW;
            let window =
                CreateWindowExW(above, w!("STATIC"), w!("Cover"), style, x, y, SIDE, SIDE, None, None, None, None);
            let window = window.unwrap();
            let _ = ShowWindow(window, SW_SHOWNOACTIVATE);
            window
        };
        pump(SETTLE);
        Self(window)
    }

    /// 与外壳的 `set_mouse_transparent` 一样的办法。
    fn let_the_mouse_through(&self) {
        // SAFETY: 自己的窗口。
        unsafe {
            let style = GetWindowLongPtrW(self.0, GWL_EXSTYLE);
            SetWindowLongPtrW(self.0, GWL_EXSTYLE, style | (WS_EX_LAYERED | WS_EX_TRANSPARENT).0 as isize);
        }
        pump(SETTLE);
    }
}

impl Drop for Cover {
    fn drop(&mut self) {
        // SAFETY: 在创建它的线程上。
        let _ = unsafe { DestroyWindow(self.0) };
    }
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn our_own_window_is_never_clicked() {
    let _turn = Turn::take();
    let mut fixture = Fixture::open("Amai Control Own Window");
    assert!(bring_to_front(fixture.window()));
    fixture.command("focus area");
    let at = middle(&mut fixture, "name");
    let cover = Cover::over(at);
    let before = pointer();
    assert_eq!(SystemInputPoster.click(at, MouseButton::Left, 1), Err(InputError::OwnWindow));
    assert_eq!(SystemInputPoster.click(at, MouseButton::Right, 1), Err(InputError::OwnWindow));
    assert_eq!(SystemInputPoster.scroll(at, 0, 3), Err(InputError::OwnWindow));
    assert_eq!(pointer(), before);

    // 让鼠标穿过之后，点到的是下面的窗口。
    cover.let_the_mouse_through();
    SystemInputPoster.click(at, MouseButton::Left, 1).unwrap();
    select_all(&fixture);
    type_into(&fixture, "through").unwrap();
    assert_eq!(text(&mut fixture, "name"), "through");
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn programs_are_opened_or_the_failure_is_reported() {
    let app = |location: String| InstalledApp { name: "Test".into(), file_name: None, app_id: None, location };
    let folder = tempfile::tempdir().unwrap();
    let file = folder.path().join("no such test.txt");
    std::fs::write(&file, "x").unwrap();
    // 测试程序把这个参数当作测试的名字，没有这样的测试，随即退出。
    let own = std::env::current_exe().unwrap().to_string_lossy().into_owned();
    SystemWorkspace.open(Some(&OpenTarget::File(file.clone())), &app(own)).unwrap();
    let missing = app(r"C:\amai-no-such-folder\missing.exe".into());
    assert!(SystemWorkspace.open(None, &missing).is_err());
    assert!(SystemWorkspace.open(Some(&OpenTarget::File(file)), &missing).is_err());
}
