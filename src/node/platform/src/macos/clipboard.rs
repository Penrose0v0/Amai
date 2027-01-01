//! 控件树看不到选区时的后备：让目标应用自己"复制"一次，取走文字，再把剪贴板恢复原样。
//!
//! - 按下菜单栏里的"拷贝"，不合成键盘事件；这一项可用，本身就是"有选区"的证据。
//! - 原来的内容**存不全就不复制**：每一项的每种类型都要读得出来、写得回去。它只在内存里停留到恢复为止，不落盘、不进日志。
//! - 只有剪贴板确实变了，上面的文字才算选区；没变的是用户自己的内容。
//! - 恢复的内容不加"临时"标记（nspasteboard.org 的约定）：那会改变用户的剪贴板，而短暂出现的那一份是目标应用写的，
//!   没有办法替它标记。
//!
//! 剪贴板对象不能在几个线程上同时用，界面也在用它，所以都在主线程上操作，每一步很短。

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2_app_kit::{
    NSApplication, NSPasteboard, NSPasteboardAccessBehavior, NSPasteboardItem, NSPasteboardTypeFileURL,
    NSPasteboardTypeString, NSPasteboardWriting,
};
use objc2_foundation::{NSArray, NSData, NSString};

use super::ax::{self, Attributes, AxFailure, AxResult, Element, System};
use super::frontmost;
use super::input::is_secure_event_input_enabled;
use super::main_loop;
use super::selection::{MESSAGE_TIMEOUT, has_content};

/// 在菜单里找"拷贝"的总时限。
const MENU_LIMIT: Duration = Duration::from_millis(250);
/// 应用把内容放上剪贴板的时限。
const COPY_LIMIT: Duration = Duration::from_millis(300);
/// 超过 [`COPY_LIMIT`] 才到的，再等这么久：到了就恢复剪贴板，但不再算作选区。
const LATE_COPY_LIMIT: Duration = Duration::from_secs(1);
const POLL_INTERVAL: Duration = Duration::from_millis(10);
/// 按下"拷贝"之前等主线程的时限：界面正忙时不值得为此等下去。
const MAIN_THREAD_LIMIT: Duration = Duration::from_millis(300);
/// 按下之后等主线程的时限：剪贴板必须恢复，界面卡住一会儿也要等到。
const RESTORE_LIMIT: Duration = Duration::from_secs(30);
/// 存下原来的内容的时限：有的类型要由放上来的应用现做，这期间界面停着。取单独一种要多久管不住，取完发现超了就不复制。
const SAVE_LIMIT: Duration = Duration::from_millis(300);
/// 为恢复剪贴板最多暂存这么多内容，再大就不复制。
const MAX_SAVED_BYTES: usize = 64 * 1024 * 1024;

/// 没有复制的原因。只说走到了哪一步，不含内容。
type Reason = &'static str;

const MAIN_THREAD_IS_BUSY: Reason = "the main thread is busy";

/// 让前台应用 `pid` 复制一次选区。阻塞：通常不到 100 毫秒，两边的主线程都很忙时最长约 2 秒。
pub(super) fn copy_selection(pid: u32) -> Option<String> {
    static CLIPBOARD: AtomicBool = AtomicBool::new(false);
    match copy_from(pid, &CLIPBOARD) {
        Ok(text) => {
            tracing::info!(length = text.chars().count(), "copied the selection");
            Some(text)
        }
        Err(reason) => {
            tracing::info!(reason, "the selection was not copied");
            None
        }
    }
}

fn copy_from(pid: u32, in_use: &'static AtomicBool) -> Result<String, Reason> {
    check_target(pid)?;
    let turn = Turn::take(in_use)?;
    let search = System::new(MESSAGE_TIMEOUT).with_deadline(Instant::now() + MENU_LIMIT);
    let command = copy_command(&Element::application(&search, pid)).ok().flatten().ok_or("no enabled Copy item")?;
    let press = || {
        let system = System::new(MESSAGE_TIMEOUT);
        // 没有回应也可能已经执行了：当作执行了，不再按第二次。
        !matches!(command.served_by(&system).perform("AXPress"), Err(AxFailure::Unavailable | AxFailure::Broken))
    };
    copy_through(Board::General, turn, || check_target(pid), press)
}

/// 菜单命令作用于前台应用里有键盘焦点的窗口：它必须仍是要读的那个应用，不能是本应用的面板，也不能正在输入密码。
fn check_target(pid: u32) -> Result<(), Reason> {
    if frontmost::frontmost_pid() != Some(pid) {
        return Err("the target is not frontmost");
    }
    if is_secure_event_input_enabled() {
        return Err("secure input is active");
    }
    if own_window_has_keyboard()? {
        return Err("an own window has the keyboard");
    }
    Ok(())
}

/// 本应用的面板可以不激活应用就拿到键盘焦点，只看前台应用是谁不够。
fn own_window_has_keyboard() -> Result<bool, Reason> {
    unsafe extern "C" {
        /// 没有界面的进程一直为空。
        static NSApp: Option<&'static NSApplication>;
    }
    // SAFETY: 这个变量只在主线程上设置，这里也在主线程上读。
    let key_window = |_| unsafe { NSApp }.is_some_and(|app| app.keyWindow().is_some());
    main_loop::run(MAIN_THREAD_LIMIT, key_window).ok_or(MAIN_THREAD_IS_BUSY)
}

// MARK: 菜单

/// 菜单栏里可用的"拷贝"。按快捷键（⌘C）找，与界面语言无关；找不到、不可用、不止一个时为 `None`。
fn copy_command<'a>(app: &Element<'a>) -> AxResult<Option<Element<'a>>> {
    /// 菜单项的修饰键：0 是只有 ⌘。
    const COMMAND_ONLY: i64 = 0;

    let shortcut = Attributes::new(["AXMenuItemCmdChar", "AXMenuItemCmdModifiers"]);
    let Some(bar) = app.element("AXMenuBar")? else { return Ok(None) };
    let mut found = None;
    // 跳过苹果菜单；只看各菜单的直接项，不展开子菜单（最近的文档、服务等）。
    for heading in bar.elements("AXChildren")?.iter().skip(1) {
        for menu in heading.elements("AXChildren")? {
            for item in menu.elements("AXChildren")? {
                let Some([key, modifiers]) = ax::optional(item.get_all(&shortcut))? else { continue };
                let is_c = key.and_then(|key| ax::text(&key)).is_some_and(|key| key.eq_ignore_ascii_case("c"));
                let modifiers = modifiers.and_then(|modifiers| ax::integer(&modifiers));
                if !is_c || modifiers != Some(COMMAND_ONLY) {
                    continue;
                }
                if found.replace(item).is_some() {
                    return Ok(None);
                }
            }
        }
    }
    let Some(item) = found else { return Ok(None) };
    let is_enabled = ax::optional(item.get("AXEnabled"))?.and_then(|enabled| ax::flag(&enabled)) == Some(true);
    let can_press = is_enabled && item.action_names()?.iter().any(|action| action == "AXPress");
    Ok(can_press.then_some(item))
}

// MARK: 复制与恢复

/// 剪贴板的使用权，同一时间只有一次读取：两次交错时，后一次会把前一次复制来的内容当成用户的。
struct Turn(&'static AtomicBool);

impl Turn {
    fn take(in_use: &'static AtomicBool) -> Result<Self, Reason> {
        if in_use.swap(true, Ordering::AcqRel) { Err("the clipboard is in use") } else { Ok(Self(in_use)) }
    }
}

impl Drop for Turn {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

/// 在哪块剪贴板上操作。
#[derive(Clone)]
enum Board {
    General,
    /// 测试自己的剪贴板。没有界面，也没有主循环：直接执行，用锁保证一次一个。
    #[cfg(test)]
    Private(Arc<tests::PrivateBoard>),
}

impl Board {
    /// 主线程在 `limit` 之内没有轮到时为 `None`，见 [`main_loop::run`]。
    fn with<R: Send + 'static>(
        &self,
        limit: Duration,
        work: impl FnOnce(&NSPasteboard) -> R + Send + 'static,
    ) -> Option<R> {
        match self {
            Self::General => main_loop::run(limit, |_| work(&NSPasteboard::generalPasteboard())),
            #[cfg(test)]
            Self::Private(board) => Some(board.with(work)),
        }
    }
}

fn copy_through(
    board: Board,
    turn: Turn,
    check: impl FnOnce() -> Result<(), Reason>,
    press: impl FnOnce() -> bool,
) -> Result<String, Reason> {
    let saved = board
        .with(MAIN_THREAD_LIMIT, |pasteboard| Saved::take(pasteboard, MAX_SAVED_BYTES))
        .ok_or(MAIN_THREAD_IS_BUSY)?;
    let saved = Arc::new(saved.ok_or("the clipboard cannot be restored")?);
    // 找菜单、存剪贴板都花时间，按下之前再确认一次。
    check()?;
    if !press() {
        return Err("the Copy item did not work");
    }
    let deadline = Instant::now() + COPY_LIMIT;
    loop {
        let is_last = Instant::now() >= deadline;
        let state = saved.clone();
        let copied = board.with(COPY_LIMIT, move |pasteboard| state.collect(pasteboard, is_last));
        match copied {
            Some(Copied::Text(text)) => return Ok(text),
            Some(Copied::Nothing) => return Err("no text was copied"),
            _ if is_last => break,
            _ => std::thread::sleep(POLL_INTERVAL),
        }
    }
    restore_late_copy(board, saved, turn);
    Err("the copy did not arrive in time")
}

/// 应用没有及时复制：之后才到的话照样恢复用户的剪贴板，在那之前一直占着使用权。
fn restore_late_copy(board: Board, saved: Arc<Saved>, turn: Turn) {
    let watch = move || {
        let _turn = turn;
        let deadline = Instant::now() + LATE_COPY_LIMIT;
        loop {
            let is_last = Instant::now() >= deadline;
            let state = saved.clone();
            let copied = board.with(RESTORE_LIMIT, move |pasteboard| state.collect(pasteboard, true));
            if is_last || !matches!(copied, Some(Copied::NotYet)) {
                break;
            }
            std::thread::sleep(POLL_INTERVAL);
        }
    };
    if let Err(error) = std::thread::Builder::new().name("clipboard-restore".into()).spawn(watch) {
        tracing::error!(%error, "could not watch for a late copy");
    }
}

enum Copied {
    NotYet,
    Text(String),
    /// 复制的不是文字。
    Nothing,
}

/// 用户的剪贴板：每一项、每种类型的内容。
struct Saved {
    change_count: isize,
    items: Vec<Vec<(String, Vec<u8>)>>,
}

impl Saved {
    /// 存不全时为 `None`。
    fn take(pasteboard: &NSPasteboard, mut room: usize) -> Option<Self> {
        if !may_read(pasteboard) {
            return None;
        }
        let (started, change_count) = (Instant::now(), pasteboard.changeCount());
        let mut items = Vec::new();
        for item in pasteboard.pasteboardItems()? {
            let mut contents = Vec::new();
            for kind in item.types() {
                let name = kind.to_string();
                if !can_be_rewritten(&name) {
                    return None;
                }
                // 声明了却没有数据（提供它的应用已经退出）：谁都取不出来，不必恢复。
                let Some(data) = item.dataForType(&kind) else { continue };
                room = room.checked_sub(data.len())?;
                contents.push((name, data.to_vec()));
                if started.elapsed() > SAVE_LIMIT {
                    return None;
                }
            }
            if contents.is_empty() {
                return None;
            }
            items.push(contents);
        }
        Some(Self { change_count, items })
    }

    /// 剪贴板变了的话，取走上面的文字，并立刻恢复原来的内容。
    ///
    /// 有的应用先清空、再写入：变了却还没有文字时再等等，除非 `is_last`。
    fn collect(&self, pasteboard: &NSPasteboard, is_last: bool) -> Copied {
        if pasteboard.changeCount() == self.change_count {
            return Copied::NotYet;
        }
        // SAFETY: 读取系统提供的常量。
        let (string, file) = unsafe { (NSPasteboardTypeString, NSPasteboardTypeFileURL) };
        let text = pasteboard.stringForType(string).map(|text| text.to_string());
        if text.is_none() && !is_last {
            return Copied::NotYet;
        }
        // 复制文件时，访达会顺带放上文件名：那不是选中的文字。
        let has_files = pasteboard.types().is_some_and(|types| types.containsObject(file));
        self.restore(pasteboard);
        match text.filter(|text| !has_files && has_content(text)) {
            Some(text) => Copied::Text(text),
            None => Copied::Nothing,
        }
    }

    fn restore(&self, pasteboard: &NSPasteboard) {
        let items: Vec<_> = self.items.iter().map(|contents| pasteboard_item(contents)).collect();
        pasteboard.clearContents();
        if !items.is_empty() && !pasteboard.writeObjects(&NSArray::from_retained_slice(&items)) {
            tracing::error!("the clipboard could not be restored");
        }
    }
}

fn pasteboard_item(contents: &[(String, Vec<u8>)]) -> Retained<ProtocolObject<dyn NSPasteboardWriting>> {
    let item = NSPasteboardItem::new();
    for (kind, data) in contents {
        item.setData_forType(&NSData::with_bytes(data), &NSString::from_str(kind));
    }
    ProtocolObject::from_retained(item)
}

/// 系统可以要求每次读剪贴板都先问用户，或者一律拒绝。要问的也不读：弹窗会打断用户，等到答复时早已超时。
fn may_read(pasteboard: &NSPasteboard) -> bool {
    // 更早的系统没有这项限制。
    !objc2::available!(macos = 15.4) || pasteboard.accessBehavior() == NSPasteboardAccessBehavior::AlwaysAllow
}

/// 写回去之后就不再是原来那样的内容，不能动。
fn can_be_rewritten(kind: &str) -> bool {
    match kind {
        // 密码管理器放上来的密码：它靠剪贴板有没有变过来决定到时清不清除，重写一遍，密码就会一直留在上面。
        "org.nspasteboard.ConcealedType" => false,
        // 另一个应用正在临时借用剪贴板。
        "org.nspasteboard.TransientType" => false,
        // 在另一台设备上复制的（通用剪贴板）：取内容要等它经网络传过来，写回去之后也不再是那台设备的。
        "com.apple.is-remote-clipboard" => false,
        // 文件承诺要由放上来的应用兑现，换了主人就取不出文件。
        _ => !kind.to_ascii_lowercase().contains("promise"),
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::sync::{Mutex, PoisonError};

    use objc2::msg_send;
    use objc2::rc::autoreleasepool;

    use super::super::ax::fake::{self, FakeServer};
    use super::*;

    const TEXT: &str = "public.utf8-plain-text";

    /// 名字唯一的剪贴板，用完释放。用户的剪贴板一次也不碰。
    pub(super) struct PrivateBoard {
        name: String,
        access: Mutex<()>,
    }

    impl PrivateBoard {
        pub(super) fn with<R>(&self, work: impl FnOnce(&NSPasteboard) -> R) -> R {
            let _access = self.access.lock().unwrap_or_else(PoisonError::into_inner);
            autoreleasepool(|_| work(&NSPasteboard::pasteboardWithName(&NSString::from_str(&self.name))))
        }
    }

    impl Drop for PrivateBoard {
        fn drop(&mut self) {
            // SAFETY: 之后不再使用这块剪贴板。
            self.with(|pasteboard| unsafe { msg_send![pasteboard, releaseGlobally] })
        }
    }

    fn board(contents: &[Vec<(&str, &[u8])>]) -> Board {
        let name = NSPasteboard::pasteboardWithUniqueName().name().to_string();
        let board = PrivateBoard { name, access: Mutex::new(()) };
        board.with(|pasteboard| write(pasteboard, contents));
        Board::Private(Arc::new(board))
    }

    fn write(pasteboard: &NSPasteboard, contents: &[Vec<(&str, &[u8])>]) {
        let owned = |(kind, data): &(&str, &[u8])| ((*kind).to_owned(), data.to_vec());
        let items: Vec<_> =
            contents.iter().map(|item| pasteboard_item(&item.iter().map(owned).collect::<Vec<_>>())).collect();
        pasteboard.clearContents();
        assert!(items.is_empty() || pasteboard.writeObjects(&NSArray::from_retained_slice(&items)));
    }

    fn read(pasteboard: &NSPasteboard) -> Vec<Vec<(String, Vec<u8>)>> {
        let data = |item: &NSPasteboardItem| {
            item.types().iter().map(|kind| (kind.to_string(), item.dataForType(&kind).unwrap().to_vec())).collect()
        };
        pasteboard.pasteboardItems().unwrap().iter().map(|item| data(&item)).collect()
    }

    fn with<R: Send + 'static>(board: &Board, work: impl FnOnce(&NSPasteboard) -> R + Send + 'static) -> R {
        board.with(Duration::ZERO, work).unwrap()
    }

    fn user_contents() -> Board {
        board(&[
            vec![
                (TEXT, "用户的文字".as_bytes()),
                ("public.rtf", b"{\\rtf1 x}"),
                ("com.amai.node-test.bytes", &[0, 255, 7]),
            ],
            vec![(TEXT, b"second item")],
        ])
    }

    fn save(board: &Board) -> Option<Saved> {
        with(board, |pasteboard| Saved::take(pasteboard, 1000))
    }

    /// 目标应用把复制的内容放上剪贴板之后，取走的结果与剪贴板上剩下的内容。
    fn collected(saved: Saved, board: &Board, copied: &'static [(&str, &[u8])], is_last: bool) -> Copied {
        with(board, move |pasteboard| {
            write(pasteboard, &[copied.to_vec()][..usize::from(!copied.is_empty())]);
            saved.collect(pasteboard, is_last)
        })
    }

    #[test]
    fn every_item_and_type_comes_back() {
        for original in [user_contents(), board(&[])] {
            let before = with(&original, read);
            let saved = save(&original).unwrap();
            let copied = collected(saved, &original, &[(TEXT, b"selected")], false);
            assert!(matches!(copied, Copied::Text(text) if text == "selected"));
            assert_eq!(with(&original, read), before);
        }
    }

    #[test]
    fn only_readable_text_that_was_just_copied_counts() {
        // 没有变：上面是用户自己的内容。
        let board = user_contents();
        let saved = save(&board).unwrap();
        assert!(matches!(with(&board, move |pasteboard| saved.collect(pasteboard, true)), Copied::NotYet));

        // 文件、空白、图片都不是选中的文字，但剪贴板同样要恢复。
        let others: [&[(&str, &[u8])]; 3] = [
            &[("public.file-url", b"file:///tmp/report.pdf"), (TEXT, b"report.pdf")],
            &[(TEXT, b"  \n")],
            &[("public.png", b"not a real image")],
        ];
        for copied in others {
            let board = user_contents();
            let before = with(&board, read);
            assert!(matches!(collected(save(&board).unwrap(), &board, copied, true), Copied::Nothing));
            assert_eq!(with(&board, read), before);
        }
    }

    /// 有的应用先清空、再写入：清空之后还要等文字。
    #[test]
    fn a_cleared_clipboard_is_given_time_to_fill() {
        let board = user_contents();
        let before = with(&board, read);
        assert!(matches!(collected(save(&board).unwrap(), &board, &[], false), Copied::NotYet));
        assert!(with(&board, read).is_empty());

        with(&board, |pasteboard| write(pasteboard, &[vec![(TEXT, "用户的文字".as_bytes())]]));
        assert!(matches!(collected(save(&board).unwrap(), &board, &[], true), Copied::Nothing));
        assert_eq!(with(&board, read), [before[0][..1].to_vec()]);
    }

    #[test]
    fn contents_that_cannot_be_restored_are_not_touched() {
        let refused = |kind, data: &[u8]| save(&board(&[vec![(TEXT, b"text"), (kind, data)]])).is_none();
        assert!(!refused("public.rtf", b"rtf"));
        assert!(refused("org.nspasteboard.ConcealedType", b"1"));
        assert!(refused("org.nspasteboard.TransientType", b"1"));
        assert!(refused("com.apple.is-remote-clipboard", b""));
        assert!(refused("com.apple.pasteboard.promised-file-content-type", b"public.png"));
        assert!(refused("public.tiff", &[0; 1000]));
    }

    #[test]
    fn a_copied_selection_is_returned_once_and_the_clipboard_restored() {
        static IN_USE: AtomicBool = AtomicBool::new(false);
        let board = user_contents();
        let before = with(&board, read);
        let press = || {
            assert!(Turn::take(&IN_USE).is_err());
            with(&board, |pasteboard| write(pasteboard, &[vec![(TEXT, b"selected")]]));
            true
        };
        let turn = Turn::take(&IN_USE).unwrap();
        assert_eq!(copy_through(board.clone(), turn, || Ok(()), press), Ok("selected".into()));
        assert_eq!(with(&board, read), before);
        assert!(Turn::take(&IN_USE).is_ok());
    }

    #[test]
    fn nothing_is_pressed_once_the_target_changed_or_the_clipboard_cannot_be_saved() {
        static IN_USE: AtomicBool = AtomicBool::new(false);
        let presses = Cell::new(0);
        let attempt = |board: &Board, check: Result<(), Reason>| {
            let press = || {
                presses.set(presses.get() + 1);
                false
            };
            copy_through(board.clone(), Turn::take(&IN_USE).unwrap(), || check, press).unwrap_err()
        };
        let board = user_contents();
        let count = with(&board, |pasteboard| pasteboard.changeCount());
        assert_eq!(attempt(&board, Err("the target is not frontmost")), "the target is not frontmost");
        assert_eq!(presses.get(), 0);
        assert_eq!(attempt(&board, Ok(())), "the Copy item did not work");
        assert_eq!(presses.replace(0), 1);
        assert_eq!(with(&board, |pasteboard| pasteboard.changeCount()), count);

        let secret = super::tests::board(&[vec![(TEXT, b"secret"), ("org.nspasteboard.ConcealedType", b"1")]]);
        assert_eq!(attempt(&secret, Ok(())), "the clipboard cannot be restored");
        assert_eq!(presses.get(), 0);
    }

    #[test]
    fn a_copy_that_arrives_late_is_undone_and_not_returned() {
        static IN_USE: AtomicBool = AtomicBool::new(false);
        let board = user_contents();
        let before = with(&board, read);
        let result = copy_through(board.clone(), Turn::take(&IN_USE).unwrap(), || Ok(()), || true);
        assert_eq!(result, Err("the copy did not arrive in time"));
        assert!(Turn::take(&IN_USE).is_err());

        with(&board, |pasteboard| write(pasteboard, &[vec![(TEXT, b"late")]]));
        let started = Instant::now();
        while with(&board, read) != before {
            assert!(started.elapsed() < Duration::from_secs(20), "the clipboard was not restored");
            std::thread::sleep(POLL_INTERVAL);
        }
        while Turn::take(&IN_USE).is_err() {
            assert!(started.elapsed() < Duration::from_secs(20), "the clipboard is still in use");
            std::thread::sleep(POLL_INTERVAL);
        }
    }

    // MARK: 菜单

    fn menu_item<'a>(server: &'a FakeServer, key: &str, modifiers: i64) -> Element<'a> {
        let item = server.element(&[
            ("AXMenuItemCmdChar", fake::text(key)),
            ("AXMenuItemCmdModifiers", fake::number(modifiers)),
            ("AXEnabled", fake::flag(true)),
        ]);
        server.set_actions(&item, &["AXPress", "AXCancel"]);
        item
    }

    /// 每个菜单一组菜单项；第一个是苹果菜单。
    fn app<'a>(server: &'a FakeServer, menus: &[&[&Element]]) -> Element<'a> {
        let headings: Vec<_> = menus
            .iter()
            .map(|items| server.container("AXMenuBarItem", &[&server.container("AXMenu", items)]))
            .collect();
        let bar = server.container("AXMenuBar", &headings.iter().collect::<Vec<_>>());
        server.element(&[("AXMenuBar", fake::handle(&bar))])
    }

    #[test]
    fn the_copy_item_is_found_by_its_shortcut() {
        let server = FakeServer::default();
        let in_apple_menu = menu_item(&server, "c", 0);
        let separator = server.element(&[]);
        let copy = menu_item(&server, "C", 0);
        let copy_style = menu_item(&server, "C", 2);
        let app = app(&server, &[&[&in_apple_menu], &[], &[&separator, &copy_style, &copy]]);
        let found = copy_command(&app).unwrap().unwrap();
        assert!(found == copy);
        assert!(!server.has_effects());
        found.perform("AXPress").unwrap();
        assert_eq!(server.effects(&copy), ["AXPress"]);
    }

    #[test]
    fn an_unusable_or_ambiguous_copy_item_is_not_used() {
        let server = FakeServer::default();
        let find = |app: &Element| copy_command(app).map(|item| item.is_some());
        assert_eq!(find(&server.element(&[])), Ok(false));

        let copy = menu_item(&server, "c", 0);
        let only = app(&server, &[&[], &[&copy]]);
        assert_eq!(find(&only), Ok(true));
        server.set_actions(&copy, &["AXCancel"]);
        assert_eq!(find(&only), Ok(false));
        server.set_actions(&copy, &["AXPress"]);
        server.set(&copy, "AXEnabled", fake::flag(false));
        assert_eq!(find(&only), Ok(false));
        server.set(&copy, "AXEnabled", fake::flag(true));

        let another = menu_item(&server, "c", 0);
        assert_eq!(find(&app(&server, &[&[], &[&copy], &[&another]])), Ok(false));
        server.stop_responding(&copy);
        assert_eq!(find(&only), Err(AxFailure::Unresponsive));
    }
}
