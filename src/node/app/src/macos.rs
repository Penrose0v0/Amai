//! macOS 上几处共用的小工具。

use std::path::{Path, PathBuf};

use objc2_foundation::NSBundle;

/// 正在运行的应用包（`.app`）；直接运行程序时没有。
pub(crate) fn bundle_path() -> Option<PathBuf> {
    let path = PathBuf::from(NSBundle::mainBundle().bundlePath().to_string());
    is_bundle(&path).then_some(path)
}

fn is_bundle(path: &Path) -> bool {
    path.extension().is_some_and(|extension| extension == "app")
}
