//! 桌面测试用的合成应用。它在自己的进程里（测试程序再启动一次自己），窗口里是标准控件与合成文字，按从标准输入
//! 收到的命令动作，测试只读它的窗口。
#![allow(dead_code, reason = "测试与探针各用一部分")]

use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::c_void;
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use amai_node_core::geometry::Rect;
use amai_node_core::platform::{AxTarget, RawWindow, WindowListSource};
use amai_node_platform::windows::windows::DesktopWindows;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{COLOR_WINDOW, HBRUSH};
use windows::Win32::System::LibraryLoader::{GetModuleHandleW, LoadLibraryW};
use windows::Win32::UI::Controls::{EM_GETFIRSTVISIBLELINE, EM_SETSEL};
use windows::Win32::UI::HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBD_EVENT_FLAGS, KEYBDINPUT, KEYEVENTF_KEYUP, MOUSE_EVENT_FLAGS,
    MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEINPUT, SendInput, SetFocus, VIRTUAL_KEY,
};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{HSTRING, PCWSTR, w};

/// 密码框里的内容，任何读取的结果里都不能出现。
pub const SECRET: &str = "never-read-this";

const VARIABLE: &str = "AMAI_TEST_FIXTURE";
const CLASS: PCWSTR = w!("AmaiSystemTestWindow");
const COMMAND: u32 = WM_APP;
const HANG: u32 = WM_APP + 1;

// MARK: 测试这一侧

/// 启动合成应用的测试函数的名字，见 [`serve`]。
pub const PROCESS: &str = "fixture_process";

pub struct Fixture {
    child: Child,
    commands: ChildStdin,
    replies: BufReader<ChildStdout>,
    handle: isize,
}

impl Fixture {
    /// 打开一个窗口，等它显示出来。不抢前台。
    pub fn open(title: &str) -> Self {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", PROCESS, "--nocapture"])
            .env(VARIABLE, title)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let commands = child.stdin.take().unwrap();
        let replies = BufReader::new(child.stdout.take().unwrap());
        let mut fixture = Self { child, commands, replies, handle: 0 };
        fixture.handle = fixture.reply().parse().unwrap();
        std::thread::sleep(Duration::from_millis(300));
        fixture
    }

    /// 执行一条命令，等它做完。命令见 [`execute`]。
    pub fn command(&mut self, command: &str) -> String {
        writeln!(self.commands, "{command}").unwrap();
        self.commands.flush().unwrap();
        self.reply()
    }

    fn reply(&mut self) -> String {
        loop {
            let mut line = String::new();
            assert_ne!(self.replies.read_line(&mut line).unwrap(), 0, "the fixture exited");
            // 测试框架自己也往标准输出写。
            if let Some(reply) = line.trim_end().split_once('@').map(|(_, reply)| reply) {
                return reply.to_owned();
            }
        }
    }

    pub fn window(&self) -> HWND {
        HWND(self.handle as *mut c_void)
    }

    pub fn id(&self) -> u32 {
        self.handle as u32
    }

    pub fn pid(&self) -> u32 {
        self.child.id()
    }

    pub fn listed(&self) -> RawWindow {
        listed(self.id())
    }

    pub fn target(&self) -> AxTarget {
        target(&self.listed())
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub fn listed(window_id: u32) -> RawWindow {
    let windows = DesktopWindows::new().snapshot().expect("window list").windows;
    windows.into_iter().find(|window| window.window_id == window_id).expect("the window is on screen")
}

pub fn target(window: &RawWindow) -> AxTarget {
    AxTarget {
        window_id: window.window_id,
        pid: window.pid,
        title: window.title.clone(),
        frame: window.frame,
        visible_region: vec![window.frame],
    }
}

/// 桌面与键盘只有一份：同一进程里的测试依次使用。结束时把前台还给原来的窗口。
pub struct Turn {
    before: isize,
    _guard: MutexGuard<'static, ()>,
}

impl Turn {
    pub fn take() -> Self {
        static DESKTOP: Mutex<()> = Mutex::new(());
        let guard = DESKTOP.lock().unwrap_or_else(PoisonError::into_inner);
        // SAFETY: 只影响当前线程；只读查询。
        let before = unsafe {
            SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            GetForegroundWindow()
        };
        Self { before: before.0 as isize, _guard: guard }
    }
}

impl Drop for Turn {
    fn drop(&mut self) {
        bring_to_front(HWND(self.before as *mut c_void));
    }
}

/// 让窗口来到前台。只有前台的进程能指定下一个前台窗口，所以先点一下自己的一个小窗口。
pub fn bring_to_front(window: HWND) -> bool {
    /// 没有它，静态控件会把点击让给下面的窗口。
    const SS_NOTIFY: u32 = 0x100;
    const WIDTH: i32 = 160;
    const HEIGHT: i32 = 60;
    // SAFETY: 窗口在这条线程上创建、收发消息、销毁。点击之前确认那一点上是自己的窗口。
    unsafe {
        if GetForegroundWindow() == window {
            return true;
        }
        let handle = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
            w!("STATIC"),
            w!("Amai Test Handle"),
            WS_POPUP | WINDOW_STYLE(SS_NOTIFY),
            0,
            0,
            WIDTH,
            HEIGHT,
            None,
            None,
            None,
            None,
        )
        .unwrap();
        let right = GetSystemMetrics(SM_CXSCREEN) - WIDTH - 20;
        let bottom = GetSystemMetrics(SM_CYSCREEN) - HEIGHT - 80;
        // 角落可能正被通知占着，挨个试。
        for (x, y) in [(right, bottom), (20, bottom), (right, 60), (20, 60)] {
            let _ = SetWindowPos(handle, Some(HWND_TOPMOST), x, y, WIDTH, HEIGHT, SWP_SHOWWINDOW | SWP_NOACTIVATE);
            pump(Duration::from_millis(100));
            let center = POINT { x: x + WIDTH / 2, y: y + HEIGHT / 2 };
            if WindowFromPoint(center) != handle {
                continue;
            }
            let mut cursor = POINT::default();
            let has_cursor = GetCursorPos(&mut cursor).is_ok();
            let _ = SetCursorPos(center.x, center.y);
            click(MOUSEEVENTF_LEFTDOWN);
            click(MOUSEEVENTF_LEFTUP);
            pump(Duration::from_millis(150));
            if has_cursor {
                let _ = SetCursorPos(cursor.x, cursor.y);
            }
            break;
        }
        let _ = SetForegroundWindow(handle);
        let _ = SetForegroundWindow(window);
        pump(Duration::from_millis(200));
        let _ = DestroyWindow(handle);
        GetForegroundWindow() == window
    }
}

/// 处理这条线程上的窗口消息，持续 `duration`。
pub fn pump(duration: Duration) {
    let until = Instant::now() + duration;
    while Instant::now() < until {
        let mut message = MSG::default();
        // SAFETY: 取出的消息当场派发，窗口都在当前线程上。
        unsafe {
            while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
                DispatchMessageW(&message);
            }
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

pub fn click(flags: MOUSE_EVENT_FLAGS) {
    wheel(flags, 0);
}

pub fn wheel(flags: MOUSE_EVENT_FLAGS, delta: i32) {
    let mouse = MOUSEINPUT { dwFlags: flags, mouseData: delta as u32, ..Default::default() };
    send(INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: mouse } });
}

/// 按下并松开一个键。先确认前台是测试窗口。
pub fn press(key: VIRTUAL_KEY) {
    hold(key, || {});
}

/// 按住一个键做一件事。出错也会松开。
pub fn hold(key: VIRTUAL_KEY, work: impl FnOnce()) {
    struct Held(VIRTUAL_KEY);
    impl Drop for Held {
        fn drop(&mut self) {
            key_event(self.0, KEYEVENTF_KEYUP);
        }
    }
    key_event(key, KEYBD_EVENT_FLAGS(0));
    let _held = Held(key);
    work();
}

fn key_event(key: VIRTUAL_KEY, flags: KEYBD_EVENT_FLAGS) {
    let input = KEYBDINPUT { wVk: key, dwFlags: flags, ..Default::default() };
    send(INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: input } });
}

fn send(input: INPUT) {
    // SAFETY: 结构的大小照实给出。
    assert_eq!(unsafe { SendInput(&[input], size_of::<INPUT>() as i32) }, 1, "input was blocked");
}

/// 窗口里的一点，屏幕坐标。
pub fn point_in(frame: Rect, x: f64, y: f64) -> POINT {
    POINT { x: (frame.x + x) as i32, y: (frame.y + y) as i32 }
}

// MARK: 合成应用这一侧

thread_local! {
    static CONTROLS: RefCell<HashMap<&'static str, HWND>> = RefCell::new(HashMap::new());
}

/// 这个进程是作为合成应用启动的。
pub fn is_requested() -> bool {
    std::env::var_os(VARIABLE).is_some()
}

/// 测试程序里名为 [`PROCESS`] 的那个测试调用它。不是作为合成应用启动的，什么都不做。
pub fn serve() {
    let Ok(title) = std::env::var(VARIABLE) else { return };
    // SAFETY: 窗口在这条线程上创建、收发消息；标题与类名在调用期间有效。
    unsafe {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let _ = LoadLibraryW(w!("Msftedit.dll"));
        let class = WNDCLASSW {
            lpfnWndProc: Some(procedure),
            hInstance: GetModuleHandleW(None).unwrap().into(),
            lpszClassName: CLASS,
            hbrBackground: HBRUSH((COLOR_WINDOW.0 + 1) as usize as *mut c_void),
            ..Default::default()
        };
        assert_ne!(RegisterClassW(&class), 0);
        let window = open_window(&title, 80);
        let controls = create_controls(window);
        CONTROLS.with_borrow_mut(|all| all.extend(controls));
        println!("@{}", window.0 as isize);
        let window = window.0 as isize;
        std::thread::spawn(move || {
            for line in std::io::stdin().lines().map_while(Result::ok) {
                let window = HWND(window as *mut c_void);
                // 命令在窗口的线程上执行，做完才返回。
                SendMessageW(window, COMMAND, None, Some(LPARAM(&raw const line as isize)));
            }
            std::process::exit(0);
        });
        let mut message = MSG::default();
        while GetMessageW(&mut message, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    std::process::exit(0);
}

unsafe fn open_window(title: &str, x: i32) -> HWND {
    // SAFETY: 见 `serve`。
    unsafe {
        let title = HSTRING::from(title);
        let window = CreateWindowExW(
            WS_EX_TOPMOST,
            CLASS,
            &title,
            WS_OVERLAPPEDWINDOW,
            x,
            80,
            1000,
            760,
            None,
            None,
            None,
            None,
        )
        .unwrap();
        let _ = ShowWindow(window, SW_SHOWNOACTIVATE);
        window
    }
}

unsafe fn create_controls(window: HWND) -> [(&'static str, HWND); 8] {
    let lines = |name: &str| (0..500).map(|line| format!("{name} line {line}")).collect::<Vec<_>>().join("\r\n");
    let editor = WS_TABSTOP | WS_BORDER | WINDOW_STYLE(ES_AUTOHSCROLL as u32);
    let multiline = WS_TABSTOP | WS_BORDER | WS_VSCROLL | WINDOW_STYLE((ES_MULTILINE | ES_AUTOVSCROLL) as u32);
    let password = editor | WINDOW_STYLE(ES_PASSWORD as u32);
    let child = |class: PCWSTR, text: &str, style: WINDOW_STYLE, (x, y, width, height): (i32, i32, i32, i32)| {
        let text = HSTRING::from(text);
        // SAFETY: 见 `serve`。
        unsafe {
            CreateWindowExW(
                WINDOW_EX_STYLE(0),
                class,
                &text,
                style | WS_CHILD | WS_VISIBLE,
                x,
                y,
                width,
                height,
                Some(window),
                None,
                None,
                None,
            )
            .unwrap()
        }
    };
    let list = child(w!("LISTBOX"), "", WS_TABSTOP | WS_BORDER | WS_VSCROLL, (500, 10, 460, 300));
    for row in 0..300 {
        let text = HSTRING::from(format!("list row {row}"));
        // SAFETY: 发给自己的控件，文字在调用期间有效。
        unsafe { SendMessageW(list, LB_ADDSTRING, None, Some(LPARAM(text.as_ptr() as isize))) };
    }
    let rich = w!("RICHEDIT50W");
    [
        ("label", child(w!("STATIC"), "Synthetic label", WINDOW_STYLE(0), (10, 10, 300, 24))),
        ("name", child(w!("EDIT"), "Synthetic value", editor, (10, 40, 300, 26))),
        ("secret", child(w!("EDIT"), SECRET, password, (10, 72, 300, 26))),
        ("rich secret", child(rich, SECRET, password, (10, 104, 300, 26))),
        ("button", child(w!("BUTTON"), "Synthetic button", WS_TABSTOP, (10, 136, 200, 30))),
        ("area", child(w!("EDIT"), &lines("area"), multiline, (10, 180, 460, 220))),
        ("rich", child(rich, &lines("rich"), multiline, (10, 420, 460, 220))),
        ("list", list),
    ]
}

unsafe extern "system" fn procedure(window: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    // SAFETY: 系统在创建窗口的线程上调用；`COMMAND` 的参数是同一进程里正在等待回答的那条线程上的字符串。
    unsafe {
        match message {
            COMMAND => {
                println!("@{}", execute(window, &*(l.0 as *const String)));
                let _ = std::io::stdout().flush();
                LRESULT(0)
            }
            HANG => {
                std::thread::sleep(Duration::from_millis(w.0 as u64));
                LRESULT(0)
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                LRESULT(0)
            }
            _ => DefWindowProcW(window, message, w, l),
        }
    }
}

/// - `focus <控件>`、`select <控件> <开始> <结束>`；
/// - `hang <毫秒>`：回答之后不再处理消息；
/// - `title <文字>`；
/// - `text <控件>`：回答里面的文字，换行写成 `|`；
/// - `place <控件>`：回答它在屏幕上的左、上、右、下；
/// - `top <控件>`：回答多行编辑框里显示着的第一行是第几行；
/// - `open <文字>`：再打开一个窗口并让它来到前台，回答它的句柄；
/// - `activate`：让第一个窗口来到前台。
unsafe fn execute(window: HWND, command: &str) -> String {
    let (verb, rest) = command.split_once(' ').unwrap_or((command, ""));
    let control = |name: &str| CONTROLS.with_borrow(|all| all[name]);
    // SAFETY: 都是自己的窗口，在它们的线程上。
    unsafe {
        match verb {
            "focus" => {
                let _ = SetFocus(Some(control(rest)));
            }
            "select" => {
                let mut parts = rest.rsplitn(3, ' ');
                let end = parts.next().unwrap().parse::<isize>().unwrap();
                let start = parts.next().unwrap().parse::<usize>().unwrap();
                let editor = control(parts.next().unwrap());
                let _ = SetFocus(Some(editor));
                SendMessageW(editor, EM_SETSEL, Some(WPARAM(start)), Some(LPARAM(end)));
            }
            "hang" => PostMessageW(Some(window), HANG, WPARAM(rest.parse().unwrap()), LPARAM(0)).unwrap(),
            "title" => SetWindowTextW(window, &HSTRING::from(rest)).unwrap(),
            "text" => {
                let mut buffer = [0u16; 1024];
                let length = GetWindowTextW(control(rest), &mut buffer) as usize;
                return String::from_utf16_lossy(&buffer[..length]).replace("\r\n", "|");
            }
            "place" => {
                let mut place = RECT::default();
                GetWindowRect(control(rest), &mut place).unwrap();
                return format!("{} {} {} {}", place.left, place.top, place.right, place.bottom);
            }
            "top" => return SendMessageW(control(rest), EM_GETFIRSTVISIBLELINE, None, None).0.to_string(),
            "open" => {
                let other = open_window(rest, 400);
                let _ = SetForegroundWindow(other);
                return (other.0 as isize).to_string();
            }
            "activate" => {
                let _ = SetForegroundWindow(window);
            }
            other => panic!("unknown command {other}"),
        }
    }
    "done".to_owned()
}
