//! 从访达或程序坞打开时，系统本来就只运行一个，再打开一次会通知正在运行的那个。这里管系统管不到的：直接运行程序、同一个应用
//! 有两份副本。

use std::path::{Path, PathBuf};
use std::process::Command;

use objc2_app_kit::NSRunningApplication;

pub(crate) fn wake_running(state_directory: &Path) {
    let Some(bundle) = running_bundle(state_directory) else {
        tracing::info!("another copy is running; it is not an application bundle, so it cannot be brought up");
        return;
    };
    // 打开一个正在运行的应用，系统会通知它。
    if let Err(error) = Command::new("/usr/bin/open").arg(bundle).status() {
        tracing::warn!(kind = ?error.kind(), "the running copy could not be brought up");
    }
}

fn running_bundle(state_directory: &Path) -> Option<PathBuf> {
    let id = std::fs::read_to_string(super::lock_file(state_directory)).ok()?;
    let application = NSRunningApplication::runningApplicationWithProcessIdentifier(id.trim().parse().ok()?)?;
    let bundle = PathBuf::from(application.bundleURL()?.path()?.to_string());
    crate::macos::is_bundle(&bundle).then_some(bundle)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_copy_that_is_not_a_bundle_cannot_be_brought_up() {
        let directory = tempfile::tempdir().unwrap();
        assert_eq!(running_bundle(directory.path()), None);
        let _held = crate::single_instance::claim(directory.path()).unwrap();
        assert_eq!(running_bundle(directory.path()), None);
    }
}
