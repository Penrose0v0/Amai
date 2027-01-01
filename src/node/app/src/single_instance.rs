//! 同一个数据目录只有一个在运行：两个一起采集、写同一个目录，数据会乱。后来的把主窗口叫出来，然后退出。

#[cfg(target_os = "macos")]
#[path = "single_instance/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "single_instance/windows.rs"]
mod system;

use std::fs::{File, OpenOptions, TryLockError};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

#[cfg(target_os = "macos")]
pub(crate) use system::listen;
#[cfg(windows)]
pub use system::quit_running;
/// 让正在运行的那个打开主窗口。
pub(crate) use system::wake_running;

pub(crate) enum Claim {
    /// 这是唯一的一个，持有到进程结束。进程无论怎样结束，系统都会松开这把锁。
    First(File),
    /// 已经有一个在运行。
    Taken,
}

pub(crate) fn claim(state_directory: &Path) -> io::Result<Claim> {
    let mut lock =
        OpenOptions::new().read(true).write(true).create(true).truncate(false).open(lock_file(state_directory))?;
    match lock.try_lock() {
        Ok(()) => {
            // 写上进程编号，后来的靠它找到这一个。
            lock.set_len(0)?;
            write!(lock, "{}", std::process::id())?;
            Ok(Claim::First(lock))
        }
        Err(TryLockError::WouldBlock) => Ok(Claim::Taken),
        Err(TryLockError::Error(error)) => Err(error),
    }
}

fn lock_file(state_directory: &Path) -> PathBuf {
    state_directory.join("app.lock")
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    #[test]
    fn only_one_copy_holds_a_data_directory() {
        let (first, other) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let held = claim(first.path()).unwrap();
        assert!(matches!(held, Claim::First(_)));
        assert!(matches!(claim(first.path()).unwrap(), Claim::Taken));
        assert!(matches!(claim(other.path()).unwrap(), Claim::First(_)));
        drop(held);
        // 同时在跑的别的测试启动进程时，那个进程在换成自己的程序之前有一瞬间也拿着这把锁。
        let is_free = (0..100).any(|_| {
            std::thread::sleep(Duration::from_millis(10));
            matches!(claim(first.path()).unwrap(), Claim::First(_))
        });
        assert!(is_free);
    }
}
