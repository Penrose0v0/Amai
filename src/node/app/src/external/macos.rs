use std::path::Path;

use amai_node_core::node::shell::{Reveal, ShellError};
use objc2::rc::Retained;
use objc2_app_kit::NSWorkspace;
use objc2_foundation::{NSArray, NSString, NSURL};

pub(crate) fn reveal(what: Reveal) -> Result<(), ShellError> {
    let workspace = NSWorkspace::sharedWorkspace();
    match what {
        Reveal::Folder(path) => {
            if !workspace.openURL(&*file(path)?) {
                return Err(ShellError("the folder could not be opened".into()));
            }
        }
        // 没有这个文件时系统什么也不做，也不说。
        Reveal::Item(path) if !path.exists() => return Err(ShellError("the file does not exist".into())),
        Reveal::Item(path) => workspace.activateFileViewerSelectingURLs(&NSArray::from_retained_slice(&[file(path)?])),
    }
    Ok(())
}

pub(crate) fn open_url(url: &str) -> Result<(), ShellError> {
    let is_open =
        NSURL::URLWithString(&NSString::from_str(url)).is_some_and(|url| NSWorkspace::sharedWorkspace().openURL(&url));
    if is_open { Ok(()) } else { Err(ShellError("the address could not be opened".into())) }
}

fn file(path: &Path) -> Result<Retained<NSURL>, ShellError> {
    let path = path.to_str().ok_or_else(|| ShellError("the path is not valid Unicode".into()))?;
    Ok(NSURL::fileURLWithPath(&NSString::from_str(path)))
}
