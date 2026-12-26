//! 读不出选区时的后备：让有焦点的控件自己"复制"一次，取走文字，再把剪贴板恢复原样。
//!
//! - 发给那个控件的是系统定义的 `WM_COPY`，不合成 Ctrl+C：按键怎样处理由拿着焦点的那一处决定（终端里是中断正在运行的命令），
//!   又会和用户还没有松开的快捷键混在一起。
//! - 原来的内容**存不全就不复制**：每种格式都要读得出来、写得回去。它只在内存里停留到恢复为止，不落盘、不进日志。
//! - 只有剪贴板确实变了，而且是那个应用放上去的，上面的文字才算选区；没变的是用户自己的内容。
//! - 恢复的内容标明不进剪贴板历史与云剪贴板：原来的那一份当时已经记过了。目标应用短暂放上去的那一份没有办法替它标明。

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{ERROR_SUCCESS, GetLastError, GlobalFree, HANDLE, HGLOBAL, HWND, SetLastError};
use windows::Win32::Graphics::Gdi::{DeleteEnhMetaFile, GetEnhMetaFileBits, HENHMETAFILE, SetEnhMetaFileBits};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, EnumClipboardFormats, GetClipboardData, GetClipboardFormatNameW, GetClipboardOwner,
    GetClipboardSequenceNumber, IsClipboardFormatAvailable, OpenClipboard, RegisterClipboardFormatW, SetClipboardData,
};
use windows::Win32::System::Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock};
use windows::Win32::System::Ole::{CF_BITMAP, CF_ENHMETAFILE, CF_HDROP, CF_METAFILEPICT, CF_PALETTE, CF_UNICODETEXT};
use windows::core::HSTRING;

use super::focus::Focus;
use super::messages::{HiddenWindow, WindowKind};
use super::selection::has_content;
use super::windows::creator_of;
use super::{controls, uia};

/// 应用把内容放上剪贴板的时限。
const COPY_LIMIT: Duration = Duration::from_millis(300);
/// 超过 [`COPY_LIMIT`] 才到的，再等这么久：到了就恢复剪贴板，但不再算作选区。
const LATE_COPY_LIMIT: Duration = Duration::from_secs(1);
const POLL_INTERVAL: Duration = Duration::from_millis(10);
/// 别的应用正开着剪贴板时等多久。复制之前不值得多等；之后必须恢复，要等到为止。
const OPEN_LIMIT: Duration = Duration::from_millis(100);
const RESTORE_LIMIT: Duration = Duration::from_secs(10);
/// 存下原来的内容的时限：有的格式要由放上来的应用现做。
const SAVE_LIMIT: Duration = Duration::from_millis(300);
/// 为恢复剪贴板最多暂存这么多内容，再大就不复制。
const MAX_SAVED_BYTES: usize = 64 * 1024 * 1024;

/// 没有复制的原因。只说走到了哪一步，不含内容。
type Reason = &'static str;

/// 让有焦点的控件 `control` 复制一次选区。调用之前要确认它有选区，而且不是密码框。
/// 阻塞：通常不到 50 毫秒，应用不回应时约半秒。
pub(super) fn copy_selection(control: HWND) -> Option<String> {
    static CLIPBOARD: AtomicBool = AtomicBool::new(false);
    let check = || {
        let is_focused = Focus::now().and_then(|focus| focus.control) == Some(control);
        if is_focused { Ok(()) } else { Err("the focus has moved") }
    };
    match copy_from(control, &CLIPBOARD, check) {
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

fn copy_from(
    control: HWND,
    in_use: &'static AtomicBool,
    check: impl Fn() -> Result<(), Reason>,
) -> Result<String, Reason> {
    check()?;
    let turn = Turn::take(in_use)?;
    let window = HiddenWindow::new(WindowKind::MessageOnly).ok_or("no window to own the clipboard")?;
    let saved = Saved::take(&window, MAX_SAVED_BYTES)?;
    // 存剪贴板花时间，复制之前再确认一次。
    check()?;
    let source = creator_of(control);
    let deadline = Instant::now() + COPY_LIMIT;
    let has_answered = controls::copy(control, COPY_LIMIT);
    loop {
        // 答过之后剪贴板还没有变的，是没有什么可以复制，或者它另外安排了时间去做。
        let is_last = Instant::now() >= deadline;
        match saved.collect(&window, source, OPEN_LIMIT, is_last) {
            Copied::Text(text) => return Ok(text),
            Copied::Nothing => return Err("no text was copied"),
            Copied::ByOthers => return Err("another app changed the clipboard"),
            Copied::NotYet if is_last => break,
            Copied::NotYet => std::thread::sleep(POLL_INTERVAL),
        }
    }
    restore_late_copy(saved, source, turn);
    Err(if has_answered { "nothing was copied" } else { "the copy did not arrive in time" })
}

/// 应用没有及时复制：之后才到的话照样恢复用户的剪贴板，在那之前一直占着使用权。
fn restore_late_copy(saved: Saved, source: u32, turn: Turn) {
    let watch = move || {
        let _turn = turn;
        let Some(window) = HiddenWindow::new(WindowKind::MessageOnly) else { return };
        let deadline = Instant::now() + LATE_COPY_LIMIT;
        while matches!(saved.collect(&window, source, RESTORE_LIMIT, true), Copied::NotYet) {
            if Instant::now() >= deadline {
                if saved.is_outdated() {
                    tracing::error!("the clipboard could not be restored");
                }
                break;
            }
            std::thread::sleep(POLL_INTERVAL);
        }
    };
    if let Err(error) = std::thread::Builder::new().name("clipboard-restore".into()).spawn(watch) {
        tracing::error!(%error, "could not watch for a late copy");
    }
}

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

// MARK: 存下与恢复

#[derive(Debug, PartialEq, Eq)]
enum Copied {
    /// 剪贴板没有变，或者内容还没有放好。
    NotYet,
    Text(String),
    /// 复制的不是文字。
    Nothing,
    /// 放上去的是别的应用：那是用户要的，不能动。
    ByOthers,
}

/// 用户的剪贴板：每种格式的内容，按原来的次序。
struct Saved {
    sequence: u32,
    contents: Vec<(u32, Content)>,
}

enum Content {
    Memory(Vec<u8>),
    /// 增强型图元文件。它不是一块内存，要换成字节才存得住。
    Metafile(Vec<u8>),
}

impl Saved {
    fn take(window: &HiddenWindow, mut room: usize) -> Result<Self, Reason> {
        let started = Instant::now();
        let clipboard = Clipboard::open(window, OPEN_LIMIT).ok_or("the clipboard is busy")?;
        if clipboard.owner().is_some_and(|owner| !controls::is_responding(owner)) {
            return Err("the owner of the clipboard is not responding");
        }
        let formats = clipboard.formats().ok_or("the clipboard cannot be listed")?;
        let is_ours = formats.iter().any(|format| name(*format) == RESTORED);
        let mut contents = Vec::new();
        for format in formats {
            let content = match treatment(format, &name(format)) {
                Treatment::Keep => clipboard.memory(format).map(Content::Memory),
                Treatment::KeepMetafile => clipboard.metafile().map(Content::Metafile),
                Treatment::Skip => None,
                Treatment::Mark if is_ours => None,
                Treatment::Mark => return Err("the clipboard is marked as not to be recorded"),
                Treatment::Refuse => return Err("the clipboard cannot be restored"),
            };
            if started.elapsed() > SAVE_LIMIT {
                return Err("the clipboard takes too long to save");
            }
            // 声明了却取不出来（提供它的应用已经退出）：谁都取不出来，不必恢复。
            let Some(content) = content else { continue };
            let (Content::Memory(bytes) | Content::Metafile(bytes)) = &content;
            room = room.checked_sub(bytes.len()).ok_or("the clipboard is too large to save")?;
            contents.push((format, content));
        }
        // SAFETY: 没有前提。现做的格式也会让它变化，所以最后才读。
        Ok(Self { sequence: unsafe { GetClipboardSequenceNumber() }, contents })
    }

    /// 剪贴板在存下之后变过。
    fn is_outdated(&self) -> bool {
        // SAFETY: 没有前提。
        unsafe { GetClipboardSequenceNumber() != self.sequence }
    }

    /// 剪贴板变了的话，取走上面的文字，并立刻恢复原来的内容。`source` 是在复制的应用。
    ///
    /// 有的应用先清空、再写入：变了却还没有文字时再等等，除非 `is_last`。
    fn collect(&self, window: &HiddenWindow, source: u32, limit: Duration, is_last: bool) -> Copied {
        if !self.is_outdated() {
            return Copied::NotYet;
        }
        let Some(clipboard) = Clipboard::open(window, limit) else { return Copied::NotYet };
        if clipboard.owner().map(creator_of) != Some(source) {
            return Copied::ByOthers;
        }
        let text = clipboard.text();
        if text.is_none() && !is_last {
            return Copied::NotYet;
        }
        // 复制文件时会顺带放上文件名：那不是选中的文字。
        let has_files = clipboard.has(FILES);
        if !clipboard.replace(&self.contents) {
            tracing::error!("the clipboard could not be restored completely");
        }
        match text.filter(|text| !has_files && has_content(text)) {
            Some(text) => Copied::Text(text),
            None => Copied::Nothing,
        }
    }
}

const BITMAP: u32 = CF_BITMAP.0 as u32;
const PALETTE: u32 = CF_PALETTE.0 as u32;
const METAFILE: u32 = CF_ENHMETAFILE.0 as u32;
const METAFILE_PICTURE: u32 = CF_METAFILEPICT.0 as u32;
const TEXT: u32 = CF_UNICODETEXT.0 as u32;
const FILES: u32 = CF_HDROP.0 as u32;

/// 恢复时加上的标记：剪贴板历史、云剪贴板与遵守约定的剪贴板工具不再记一遍。
const MARKS: [&str; 3] =
    ["ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard"];
/// 说明上面几个是恢复时加上的，不是内容本来就有。
const RESTORED: &str = "Amai Restored Clipboard";

/// 一种格式怎样保存。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Treatment {
    Keep,
    KeepMetafile,
    /// 系统会由别的格式再做出来，或者只对原来的应用有意义。
    Skip,
    /// 不要记录这份内容的标记。本来就有的话，放上来的多半是密码管理器：它靠剪贴板有没有变过来决定到时清不清除，
    /// 重写一遍，密码就会一直留在上面。
    Mark,
    /// 写回去之后就不再是原来那样的内容。
    Refuse,
}

fn treatment(format: u32, name: &str) -> Treatment {
    match format {
        // 与设备有关的位图、旧式图元文件：系统会由 DIB 与增强型图元文件再做出来。
        BITMAP | PALETTE | METAFILE_PICTURE => return Treatment::Skip,
        METAFILE => return Treatment::KeepMetafile,
        // 由放上来的应用自己画的（`CF_OWNERDISPLAY`、`CF_DSP…`）与它私有的（`CF_PRIVATE…`、`CF_GDIOBJ…`）。
        0x80..=0x8F | 0x200..=0x3FF => return Treatment::Refuse,
        _ => {}
    }
    match name {
        // OLE 用它找到原来的应用。换了主人之后再留着，粘贴的一方会去找一个不相干的窗口。
        "DataObject" => Treatment::Skip,
        // 还没有写成文件的内容要由放上来的应用一份份给出，这里取不全。
        "FileContents" | "FileGroupDescriptor" | "FileGroupDescriptorW" => Treatment::Refuse,
        "Clipboard Viewer Ignore" | RESTORED => Treatment::Mark,
        _ if MARKS.contains(&name) => Treatment::Mark,
        _ => Treatment::Keep,
    }
}

/// 登记过的格式的名字。系统定义的没有。
fn name(format: u32) -> String {
    let mut buffer = [0u16; 256];
    // SAFETY: 缓冲区长度由切片给出。
    let length = unsafe { GetClipboardFormatNameW(format, &mut buffer) };
    String::from_utf16_lossy(&buffer[..usize::try_from(length).unwrap_or(0)])
}

// MARK: 系统的剪贴板

/// 打开着的剪贴板：这期间别的应用不能改它，也读不了它。离开时关上。
struct Clipboard;

impl Clipboard {
    /// `window` 成为之后写入内容的主人。
    fn open(window: &HiddenWindow, limit: Duration) -> Option<Self> {
        let deadline = Instant::now() + limit;
        loop {
            // SAFETY: 窗口有效。
            if unsafe { OpenClipboard(Some(window.handle())) }.is_ok() {
                return Some(Self);
            }
            if Instant::now() >= deadline {
                return None;
            }
            std::thread::sleep(POLL_INTERVAL);
        }
    }

    /// 放上现在这些内容的窗口。它已经不在了的没有。
    fn owner(&self) -> Option<HWND> {
        // SAFETY: 没有前提。
        unsafe { GetClipboardOwner() }.ok()
    }

    /// 上面的各种格式，按放上来的次序；系统由它们做出来的排在后面。
    fn formats(&self) -> Option<Vec<u32>> {
        let mut formats = Vec::new();
        let mut format = 0;
        loop {
            // SAFETY: 剪贴板打开着。先清掉错误码，才能分清列完了与失败。
            let (next, error) = unsafe {
                SetLastError(ERROR_SUCCESS);
                (EnumClipboardFormats(format), GetLastError())
            };
            if next == 0 {
                return (error == ERROR_SUCCESS).then_some(formats);
            }
            formats.push(next);
            format = next;
        }
    }

    fn has(&self, format: u32) -> bool {
        // SAFETY: 没有前提。
        unsafe { IsClipboardFormatAvailable(format) }.is_ok()
    }

    /// 以一块内存存放的内容。
    fn memory(&self, format: u32) -> Option<Vec<u8>> {
        // SAFETY: 句柄归剪贴板所有，在它关上之前有效；锁住期间指针指向 `GlobalSize` 那么大的内存。
        unsafe {
            let memory = HGLOBAL(GetClipboardData(format).ok()?.0);
            let length = GlobalSize(memory);
            if length == 0 {
                return Some(Vec::new());
            }
            let start = GlobalLock(memory).cast::<u8>();
            if start.is_null() {
                return None;
            }
            let bytes = std::slice::from_raw_parts(start, length).to_vec();
            // 仍被别处锁着时也返回错误，没有意义。
            let _ = GlobalUnlock(memory);
            Some(bytes)
        }
    }

    fn metafile(&self) -> Option<Vec<u8>> {
        // SAFETY: 句柄归剪贴板所有，在它关上之前有效；缓冲区按先问到的大小给出。
        unsafe {
            let metafile = HENHMETAFILE(GetClipboardData(METAFILE).ok()?.0);
            let mut bytes = vec![0; GetEnhMetaFileBits(metafile, None) as usize];
            let copied = GetEnhMetaFileBits(metafile, Some(&mut bytes)) as usize;
            (copied > 0 && copied == bytes.len()).then_some(bytes)
        }
    }

    fn text(&self) -> Option<String> {
        let bytes = self.memory(TEXT)?;
        let units = bytes.as_chunks().0.iter().map(|unit| u16::from_le_bytes(*unit));
        Some(uia::text(&units.take_while(|unit| *unit != 0).collect::<Vec<_>>()))
    }

    /// 清空，换成这些内容。全部放好时返回真。
    fn replace(&self, contents: &[(u32, Content)]) -> bool {
        // SAFETY: 剪贴板打开着。
        let mut is_complete = unsafe { EmptyClipboard() }.is_ok();
        for (format, content) in contents {
            is_complete &= self.put(*format, content);
        }
        if !contents.is_empty() {
            for mark in MARKS.iter().chain([&RESTORED]) {
                // SAFETY: 名字在调用期间有效。
                let format = unsafe { RegisterClipboardFormatW(&HSTRING::from(*mark)) };
                // 后两项的内容是一个数，0 表示不许；第一项只看有没有。
                is_complete &= self.put(format, &Content::Memory(vec![0; 4]));
            }
        }
        is_complete
    }

    fn put(&self, format: u32, content: &Content) -> bool {
        match content {
            Content::Memory(bytes) => self.put_memory(format, bytes).is_ok(),
            // SAFETY: 新做的图元文件成功放上去之后归剪贴板，否则由这里删掉。
            Content::Metafile(bytes) => unsafe {
                let metafile = SetEnhMetaFileBits(bytes);
                let is_put = SetClipboardData(format, Some(HANDLE(metafile.0))).is_ok();
                if !is_put {
                    let _ = DeleteEnhMetaFile(Some(metafile));
                }
                is_put
            },
        }
    }

    fn put_memory(&self, format: u32, bytes: &[u8]) -> windows::core::Result<()> {
        // SAFETY: 新分配的内存至少有 `bytes` 那么大，锁住期间指针有效；成功放上去之后归剪贴板，否则由这里释放。
        unsafe {
            let memory = GlobalAlloc(GMEM_MOVEABLE, bytes.len().max(1))?;
            let start = GlobalLock(memory).cast::<u8>();
            if !start.is_null() {
                start.copy_from_nonoverlapping(bytes.as_ptr(), bytes.len());
                let _ = GlobalUnlock(memory);
                if SetClipboardData(format, Some(HANDLE(memory.0))).is_ok() {
                    return Ok(());
                }
            }
            let error = windows::core::Error::from_thread();
            let _ = GlobalFree(Some(memory));
            Err(error)
        }
    }
}

impl Drop for Clipboard {
    fn drop(&mut self) {
        // SAFETY: 由 `open` 打开，只关一次。
        let _ = unsafe { CloseClipboard() };
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::channel;
    use std::sync::{Mutex, MutexGuard, PoisonError};

    use windows::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
    use windows::Win32::Graphics::Gdi::{CloseEnhMetaFile, CreateEnhMetaFileW, Rectangle};
    use windows::Win32::System::StationsAndDesktops::{GetProcessWindowStation, GetUserObjectInformationW, UOI_NAME};
    use windows::Win32::UI::Controls::EM_SETSEL;
    use windows::Win32::UI::WindowsAndMessaging::{
        CallWindowProcW, CreateWindowExW, DispatchMessageW, ES_MULTILINE, GCLP_WNDPROC, GWLP_USERDATA, GWLP_WNDPROC,
        GetClassLongPtrW, GetMessageW, GetWindowLongPtrW, HWND_MESSAGE, MSG, PostMessageW, SendMessageW,
        SetWindowLongPtrW, WINDOW_EX_STYLE, WINDOW_STYLE, WM_APP, WM_COPY, WM_QUIT, WNDPROC,
    };
    use windows::core::w;

    use super::super::windows::{window_handle, window_id};
    use super::*;

    /// 剪贴板属于窗口站，SSH 会话有自己的。在用户的桌面上绝不能跑：会读到、改动用户的剪贴板。
    fn private_clipboard() -> MutexGuard<'static, ()> {
        static CLIPBOARD: Mutex<()> = Mutex::new(());
        let mut name = [0u16; 64];
        // SAFETY: 缓冲区的大小如实给出；窗口站的句柄不需要关闭。
        unsafe {
            let station = GetProcessWindowStation().expect("a window station");
            let size = size_of_val(&name) as u32;
            GetUserObjectInformationW(HANDLE(station.0), UOI_NAME, Some(name.as_mut_ptr().cast()), size, None)
                .expect("the name of the window station");
        }
        let name = String::from_utf16_lossy(&name);
        assert_ne!(name.trim_end_matches('\0').to_lowercase(), "winsta0", "this is the clipboard in use");
        CLIPBOARD.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn hidden() -> HiddenWindow {
        HiddenWindow::new(WindowKind::MessageOnly).expect("a hidden window")
    }

    fn registered(name: &str) -> u32 {
        // SAFETY: 名字在调用期间有效。
        unsafe { RegisterClipboardFormatW(&HSTRING::from(name)) }
    }

    fn text(value: &str) -> (u32, Content) {
        (TEXT, Content::Memory(value.encode_utf16().chain([0]).flat_map(u16::to_le_bytes).collect()))
    }

    fn custom(name: &str, bytes: &[u8]) -> (u32, Content) {
        (registered(name), Content::Memory(bytes.to_vec()))
    }

    /// 像一个应用那样放上内容，不带恢复时的标记。窗口留着，它是剪贴板的主人。
    fn copied_by_app(contents: &[(u32, Content)]) -> HiddenWindow {
        let window = hidden();
        let clipboard = Clipboard::open(&window, OPEN_LIMIT).expect("the clipboard");
        // SAFETY: 剪贴板打开着。
        unsafe { EmptyClipboard() }.expect("emptied");
        for (format, content) in contents {
            assert!(clipboard.put(*format, content));
        }
        drop(clipboard);
        window
    }

    /// 现在上面的内容，不含系统顺带做出来的与恢复时的标记。
    fn contents_on(formats: &[u32]) -> Vec<Option<Vec<u8>>> {
        let window = hidden();
        let clipboard = Clipboard::open(&window, OPEN_LIMIT).expect("the clipboard");
        let read = |format: &u32| if *format == METAFILE { clipboard.metafile() } else { clipboard.memory(*format) };
        formats.iter().map(|format| clipboard.has(*format).then(|| read(format)).flatten()).collect()
    }

    fn text_on_clipboard() -> Option<String> {
        Clipboard::open(&hidden(), OPEN_LIMIT).expect("the clipboard").text()
    }

    fn is_marked() -> bool {
        MARKS.iter().chain([&RESTORED]).all(|mark| contents_on(&[registered(mark)])[0].as_deref() == Some(&[0; 4]))
    }

    /// 一张 2×2 的位图。
    fn picture() -> (u32, Content) {
        let mut bytes = Vec::new();
        for value in [40u32, 2, 2, 1 | 32 << 16, 0, 16, 0, 0, 0, 0, 0x00FF_0000, 0x0000_FF00, 0x0000_00FF, 0x00FF_FFFF]
        {
            bytes.extend(value.to_le_bytes());
        }
        (windows::Win32::System::Ole::CF_DIB.0.into(), Content::Memory(bytes))
    }

    fn drawing() -> (u32, Content) {
        // SAFETY: 画布与图元文件都只在这里用，用完删掉。
        unsafe {
            let canvas = CreateEnhMetaFileW(None, None, None, None);
            let _ = Rectangle(canvas, 1, 1, 20, 20);
            let metafile = CloseEnhMetaFile(canvas);
            let mut bytes = vec![0; GetEnhMetaFileBits(metafile, None) as usize];
            GetEnhMetaFileBits(metafile, Some(&mut bytes));
            let _ = DeleteEnhMetaFile(Some(metafile));
            assert!(!bytes.is_empty());
            (METAFILE, Content::Metafile(bytes))
        }
    }

    /// 另一条线程上的一个多行输入框。
    struct Edit {
        id: u32,
        thread: Option<std::thread::JoinHandle<()>>,
    }

    impl Edit {
        fn new(text: &'static str, selected: std::ops::Range<usize>) -> Self {
            Self::slow(text, selected, Duration::ZERO)
        }

        /// 收到 `WM_COPY` 之后过 `delay` 才去复制。
        fn slow(text: &'static str, selected: std::ops::Range<usize>, delay: Duration) -> Self {
            let (report, window) = channel();
            let thread = std::thread::spawn(move || {
                let style = WINDOW_STYLE(ES_MULTILINE as u32);
                // SAFETY: 窗口与消息循环在同一条线程上，用完随线程销毁。
                unsafe {
                    let edit = CreateWindowExW(
                        WINDOW_EX_STYLE(0),
                        w!("EDIT"),
                        &HSTRING::from(text),
                        style,
                        0,
                        0,
                        200,
                        100,
                        Some(HWND_MESSAGE),
                        None,
                        None,
                        None,
                    )
                    .expect("an edit control");
                    SendMessageW(edit, EM_SETSEL, Some(WPARAM(selected.start)), Some(LPARAM(selected.end as isize)));
                    SetWindowLongPtrW(edit, GWLP_USERDATA, delay.as_millis() as isize);
                    SetWindowLongPtrW(edit, GWLP_WNDPROC, handle_slowly as *const () as isize);
                    report.send(window_id(edit)).expect("someone is waiting");
                    let mut message = MSG::default();
                    while GetMessageW(&mut message, None, 0, 0).as_bool() {
                        if message.message == WM_APP {
                            std::thread::sleep(Duration::from_millis(message.wParam.0 as u64));
                        } else {
                            DispatchMessageW(&message);
                        }
                    }
                }
            });
            Self { id: window.recv().expect("the control"), thread: Some(thread) }
        }

        fn window(&self) -> HWND {
            window_handle(self.id)
        }

        /// 接下来这么久不处理消息。
        fn stall(&self, duration: Duration) {
            self.post(WM_APP, duration.as_millis() as usize);
            // 等它取到这条消息，之后发去的都要等。
            std::thread::sleep(Duration::from_millis(30));
        }

        fn post(&self, message: u32, value: usize) {
            // SAFETY: 参数都是数。
            unsafe { PostMessageW(Some(self.window()), message, WPARAM(value), LPARAM(0)) }.expect("posted");
        }
    }

    unsafe extern "system" fn handle_slowly(window: HWND, message: u32, wide: WPARAM, long: LPARAM) -> LRESULT {
        // SAFETY: 由系统在窗口的线程上调用；`EDIT` 类登记的过程就是这个窗口原来的过程。
        unsafe {
            if message == WM_COPY {
                std::thread::sleep(Duration::from_millis(GetWindowLongPtrW(window, GWLP_USERDATA) as u64));
            }
            let original = std::mem::transmute::<usize, WNDPROC>(GetClassLongPtrW(window, GCLP_WNDPROC));
            CallWindowProcW(original, window, message, wide, long)
        }
    }

    impl Drop for Edit {
        fn drop(&mut self) {
            self.post(WM_QUIT, 0);
            let _ = self.thread.take().map(std::thread::JoinHandle::join);
        }
    }

    fn wait_until_free(in_use: &'static AtomicBool) {
        let deadline = Instant::now() + 4 * LATE_COPY_LIMIT;
        while in_use.load(Ordering::Acquire) {
            assert!(Instant::now() < deadline, "the clipboard is still in use");
            std::thread::sleep(POLL_INTERVAL);
        }
    }

    #[test]
    #[ignore = "占用所在窗口站的剪贴板，只在 SSH 会话里跑"]
    fn every_format_comes_back_and_is_kept_out_of_the_history() {
        let _clipboard = private_clipboard();
        let contents = [
            text("what the user copied\r\nin two lines"),
            custom("HTML Format", b"<b>what</b> the user copied\0"),
            custom("Rich Text Format", b"{\\rtf1 what the user copied}"),
            picture(),
            drawing(),
            custom("Amai Test Large", &[7; 300_000]),
        ];
        let formats: Vec<u32> = contents.iter().map(|(format, _)| *format).collect();
        let _user = copied_by_app(&contents);
        let before = contents_on(&formats);
        assert!(before.iter().all(Option::is_some));

        let window = hidden();
        let saved = Saved::take(&window, MAX_SAVED_BYTES).expect("saved");
        assert_eq!(contents_on(&formats), before, "saving only reads");
        let _app = copied_by_app(&[text("selected words")]);
        let copied = saved.collect(&window, std::process::id(), OPEN_LIMIT, false);

        assert_eq!(copied, Copied::Text("selected words".into()));
        assert_eq!(contents_on(&formats), before);
        // 系统照样能由它们做出别的格式。
        let synthesized = Clipboard::open(&window, OPEN_LIMIT).expect("the clipboard");
        assert!([BITMAP, METAFILE_PICTURE, 1].iter().all(|format| synthesized.has(*format)));
        drop(synthesized);
        assert!(is_marked());
    }

    #[test]
    #[ignore = "占用所在窗口站的剪贴板，只在 SSH 会话里跑"]
    fn only_readable_text_that_was_just_copied_counts() {
        let _clipboard = private_clipboard();
        let user = copied_by_app(&[text("what the user copied")]);
        let window = hidden();
        let mine = std::process::id();
        let collect = |saved: &Saved, source| saved.collect(&window, source, OPEN_LIMIT, true);
        let take = || Saved::take(&window, MAX_SAVED_BYTES).expect("saved");

        // 没有变过的是用户自己的内容。
        assert_eq!(collect(&take(), mine), Copied::NotYet);
        assert!(!is_marked());
        drop(user);

        let files = (FILES, Content::Memory(vec![0; 24]));
        let cases = [
            vec![text(" \r\n\t")],
            vec![text("\u{FFFC}")],
            vec![picture()],
            // 复制文件时会顺带放上文件名。
            vec![files, text("report.txt")],
            Vec::new(),
        ];
        for contents in cases {
            let saved = take();
            let _app = copied_by_app(&contents);
            assert_eq!(collect(&saved, mine), Copied::Nothing);
            assert_eq!(text_on_clipboard().as_deref(), Some("what the user copied"));
        }

        // 另一个应用恰好在这时复制了别的：那是用户要的。
        let saved = take();
        let _other = copied_by_app(&[text("copied elsewhere")]);
        assert_eq!(collect(&saved, mine + 1), Copied::ByOthers);
        assert_eq!(text_on_clipboard().as_deref(), Some("copied elsewhere"));
    }

    #[test]
    #[ignore = "占用所在窗口站的剪贴板，只在 SSH 会话里跑"]
    fn a_cleared_clipboard_is_given_time_to_fill() {
        let _clipboard = private_clipboard();
        let _user = copied_by_app(&[text("what the user copied")]);
        let window = hidden();
        let saved = Saved::take(&window, MAX_SAVED_BYTES).expect("saved");
        let collect = |is_last| saved.collect(&window, std::process::id(), OPEN_LIMIT, is_last);

        let _app = copied_by_app(&[]);
        assert_eq!(collect(false), Copied::NotYet);
        assert_eq!(text_on_clipboard(), None, "nothing is restored while the app is still at it");

        let _app = copied_by_app(&[text("selected words")]);
        assert_eq!(collect(false), Copied::Text("selected words".into()));
        assert_eq!(text_on_clipboard().as_deref(), Some("what the user copied"));
    }

    #[test]
    #[ignore = "占用所在窗口站的剪贴板，只在 SSH 会话里跑"]
    fn contents_that_cannot_be_restored_are_not_touched() {
        static IN_USE: AtomicBool = AtomicBool::new(false);
        let _clipboard = private_clipboard();
        let edit = Edit::new("selected words", 0..8);
        let copy = || copy_from(edit.window(), &IN_USE, || Ok(()));
        let cases = [
            (custom("FileContents", b"part"), "the clipboard cannot be restored"),
            ((0x200, Content::Memory(vec![1])), "the clipboard cannot be restored"),
            (custom("Clipboard Viewer Ignore", &[1]), "the clipboard is marked as not to be recorded"),
            (custom(MARKS[0], &[1]), "the clipboard is marked as not to be recorded"),
        ];
        for (content, reason) in cases {
            let format = content.0;
            let _user = copied_by_app(&[text("what the user copied"), content]);
            assert_eq!(copy(), Err(reason));
            assert_eq!(text_on_clipboard().as_deref(), Some("what the user copied"));
            assert!(contents_on(&[format])[0].is_some());
        }

        let _user = copied_by_app(&[text("what the user copied")]);
        assert_eq!(Saved::take(&hidden(), 10).err(), Some("the clipboard is too large to save"));
        let window = hidden();
        let opened = Clipboard::open(&window, OPEN_LIMIT).expect("the clipboard");
        assert_eq!(copy(), Err("the clipboard is busy"));
        drop(opened);
        assert!(!is_marked());
    }

    #[test]
    #[ignore = "占用所在窗口站的剪贴板，只在 SSH 会话里跑"]
    fn a_selection_is_copied_and_the_clipboard_restored_every_time() {
        static IN_USE: AtomicBool = AtomicBool::new(false);
        let _clipboard = private_clipboard();
        let edit = Edit::new("not this\r\nselected\r\nwords, nor this", 10..25);
        assert_eq!(controls::selected_length(edit.window()), Ok(15));
        assert_eq!(controls::has_mask(edit.window()), Ok(false));

        let _user = copied_by_app(&[text("what the user copied"), picture()]);
        // 第二次时上面是恢复过的内容，带着恢复时的标记。
        for _ in 0..2 {
            assert_eq!(copy_from(edit.window(), &IN_USE, || Ok(())).as_deref(), Ok("selected\nwords"));
            assert_eq!(text_on_clipboard().as_deref(), Some("what the user copied"));
            assert!(contents_on(&[picture().0])[0].is_some() && is_marked());
            assert!(!IN_USE.load(Ordering::Acquire));
        }

        // 用户又复制了别的：标记不会留在新的内容上。
        let _user = copied_by_app(&[]);
        assert_eq!(copy_from(edit.window(), &IN_USE, || Ok(())).as_deref(), Ok("selected\nwords"));
        assert_eq!(contents_on(&[TEXT, registered(RESTORED)]), [None, None], "it was empty before");
    }

    #[test]
    #[ignore = "占用所在窗口站的剪贴板，只在 SSH 会话里跑"]
    fn nothing_is_copied_once_the_focus_has_moved() {
        static IN_USE: AtomicBool = AtomicBool::new(false);
        let _clipboard = private_clipboard();
        let edit = Edit::new("selected words", 0..8);
        let _user = copied_by_app(&[text("what the user copied")]);
        // SAFETY: 没有前提。
        let sequence = || unsafe { GetClipboardSequenceNumber() };
        let before = sequence();

        for allowed in [0, 1] {
            let checks = std::cell::Cell::new(0);
            let check = || {
                checks.set(checks.get() + 1);
                if checks.get() > allowed { Err("the focus has moved") } else { Ok(()) }
            };
            assert_eq!(copy_from(edit.window(), &IN_USE, check), Err("the focus has moved"));
        }
        IN_USE.store(true, Ordering::Release);
        assert_eq!(copy_from(edit.window(), &IN_USE, || Ok(())), Err("the clipboard is in use"));
        assert_eq!(sequence(), before);
        // 控件里没有选中什么时，它自己不会去动剪贴板。
        IN_USE.store(false, Ordering::Release);
        let caret = Edit::new("nothing selected", 3..3);
        assert_eq!(controls::selected_length(caret.window()), Ok(0));
        assert_eq!(copy_from(caret.window(), &IN_USE, || Ok(())), Err("nothing was copied"));
        wait_until_free(&IN_USE);
        assert_eq!(sequence(), before);
    }

    #[test]
    #[ignore = "占用所在窗口站的剪贴板，只在 SSH 会话里跑"]
    fn a_copy_that_arrives_late_is_undone_and_not_returned() {
        static IN_USE: AtomicBool = AtomicBool::new(false);
        let _clipboard = private_clipboard();
        let edit = Edit::slow("selected words", 0..8, COPY_LIMIT + Duration::from_millis(300));
        // 别人清空剪贴板时要等主人的窗口答复，而这条线程接下来不处理消息。
        drop(copied_by_app(&[text("what the user copied")]));

        let started = Instant::now();
        assert_eq!(copy_from(edit.window(), &IN_USE, || Ok(())), Err("the copy did not arrive in time"));
        assert!(started.elapsed() < COPY_LIMIT + Duration::from_millis(150), "{:?}", started.elapsed());
        assert_eq!(copy_from(edit.window(), &IN_USE, || Ok(())), Err("the clipboard is in use"));
        wait_until_free(&IN_USE);

        assert_eq!(text_on_clipboard().as_deref(), Some("what the user copied"));
        assert!(is_marked(), "the late copy did arrive");
    }

    /// 应用一直没有开始处理的，系统会撤回：它恢复之后不会再动剪贴板。
    #[test]
    #[ignore = "占用所在窗口站的剪贴板，只在 SSH 会话里跑"]
    fn an_app_that_hangs_does_not_copy_afterwards() {
        static IN_USE: AtomicBool = AtomicBool::new(false);
        let _clipboard = private_clipboard();
        let edit = Edit::new("selected words", 0..8);
        let _user = copied_by_app(&[text("what the user copied")]);

        edit.stall(COPY_LIMIT + Duration::from_millis(300));
        assert_eq!(copy_from(edit.window(), &IN_USE, || Ok(())), Err("the copy did not arrive in time"));
        wait_until_free(&IN_USE);

        assert_eq!(controls::selected_length(edit.window()), Ok(8), "it is back");
        assert_eq!(text_on_clipboard().as_deref(), Some("what the user copied"));
        assert!(!is_marked());
    }
}
