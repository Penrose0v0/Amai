use std::path::Path;
use std::sync::mpsc;
use std::time::Duration;

use amai_node_core::node::shell::{Reveal, ShellError};
use windows::Win32::UI::Shell::{ILCreateFromPathW, ILFree, SHOpenFolderAndSelectItems, ShellExecuteW};
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
use windows::core::{Error, HSTRING, w};

pub(crate) fn reveal(what: Reveal) -> Result<(), ShellError> {
    match what {
        Reveal::Folder(path) if !path.is_dir() => Err(ShellError("the folder does not exist".into())),
        Reveal::Folder(path) => {
            let path = HSTRING::from(path.as_os_str());
            in_apartment(move || open(&path))
        }
        Reveal::Item(path) => {
            let path = path.to_owned();
            in_apartment(move || select(&path))
        }
    }
}

pub(crate) fn open_url(url: &str) -> Result<(), ShellError> {
    let url = HSTRING::from(url);
    in_apartment(move || open(&url))
}

/// 用这一类东西缺省的程序打开。
fn open(target: &HSTRING) -> windows::core::Result<()> {
    // SAFETY: 字符串在调用期间有效。
    let result = unsafe { ShellExecuteW(None, w!("open"), target, None, None, SW_SHOWNORMAL) };
    // 大于 32 表示成功，否则错误在线程的错误码里。
    if result.0 as usize > 32 { Ok(()) } else { Err(Error::from_thread()) }
}

fn select(path: &Path) -> windows::core::Result<()> {
    // SAFETY: 返回的标识由这里释放；空指针表示没有这个文件。
    unsafe {
        let item = ILCreateFromPathW(&HSTRING::from(path.as_os_str()));
        if item.is_null() {
            return Err(Error::from_thread());
        }
        let result = SHOpenFolderAndSelectItems(item, None, 0);
        ILFree(Some(item));
        result
    }
}

/// 很久没有结果时不再等：可能正在启动一个很慢的程序。
fn in_apartment(work: impl FnOnce() -> windows::core::Result<()> + Send + 'static) -> Result<(), ShellError> {
    const LIMIT: Duration = Duration::from_secs(5);
    let (reply, result) = mpsc::channel();
    crate::win32::in_apartment(move || {
        let _ = reply.send(work());
    });
    match result.recv_timeout(LIMIT) {
        Ok(result) => result.map_err(|error| ShellError(error.message())),
        Err(_) => {
            tracing::info!("an external program is taking long to open");
            Ok(())
        }
    }
}
