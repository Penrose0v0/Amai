//! 写文件的共同做法。
//!
//! 先写到同一目录里的临时文件，再换到目标位置：写到一半失败、进程被杀时，原来的文件还是完整的。
//! 应用自己的新文件只有当前用户能读写（Unix 上是 0600）；Windows 上由用户目录的访问控制保证，不另设。

use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::path::Path;
use std::thread::sleep;
use std::time::{Duration, Instant};

use tempfile::NamedTempFile;

/// 换掉（或新建）一个文件。能重新生成的内容用它。
pub(crate) fn replace(path: &Path, contents: &[u8]) -> io::Result<()> {
    write(path, contents, false)
}

/// 与 [`replace`] 相同，另外等内容真正写进磁盘：断电之后也不会剩下一个空文件。设置一类丢了就没有的内容用它。
pub(crate) fn replace_durably(path: &Path, contents: &[u8]) -> io::Result<()> {
    write(path, contents, true)
}

fn write(path: &Path, contents: &[u8], durable: bool) -> io::Result<()> {
    let mut temporary = temporary_name().tempfile_in(directory(path)?)?;
    temporary.write_all(contents)?;
    if durable {
        temporary.as_file().sync_all()?;
    }
    put_in_place(temporary, path)
}

/// 换掉（或新建）用户自己的文件夹里的文件（导出）。权限不收紧：原有的保持不变，新文件用系统的缺省权限。
pub(crate) fn replace_shared(path: &Path, contents: &[u8]) -> io::Result<()> {
    let mut temporary = shared_temporary(directory(path)?)?;
    temporary.write_all(contents)?;
    #[cfg(unix)]
    if let Ok(existing) = std::fs::metadata(path) {
        temporary.as_file().set_permissions(existing.permissions())?;
    }
    put_in_place(temporary, path)
}

fn put_in_place(temporary: NamedTempFile, path: &Path) -> io::Result<()> {
    let mut temporary = Some(temporary);
    when_free(|| match temporary.take().expect("given back after every failure").persist(path) {
        Ok(_) => Ok(()),
        Err(failed) => {
            temporary = Some(failed.file);
            Err(failed.error)
        }
    })
}

/// 做一次文件操作；文件正被别的程序占着时等它放开，至多两秒，之后把错误交给调用方。
///
/// 只在 Windows 上会等：杀毒与索引程序会短暂打开刚写好的文件，这时它换不掉、删不掉，有时也读不了。
pub(crate) fn when_free<T>(mut attempt: impl FnMut() -> io::Result<T>) -> io::Result<T> {
    const LONGEST_WAIT: Duration = Duration::from_secs(2);
    const LONGEST_PAUSE: Duration = Duration::from_millis(100);
    let started = Instant::now();
    let mut pause = Duration::from_millis(5);
    loop {
        match attempt() {
            Err(error) if is_occupied(&error) && started.elapsed() < LONGEST_WAIT => {
                sleep(pause);
                pause = (pause * 2).min(LONGEST_PAUSE);
            }
            result => return result,
        }
    }
}

fn is_occupied(error: &io::Error) -> bool {
    /// `ERROR_ACCESS_DENIED`、`ERROR_SHARING_VIOLATION`、`ERROR_LOCK_VIOLATION`。
    const OCCUPIED: [i32; 3] = [5, 32, 33];
    cfg!(windows) && error.raw_os_error().is_some_and(|code| OCCUPIED.contains(&code))
}

/// 用户自己的文件夹里的临时文件，权限是系统的缺省。
pub(crate) fn shared_temporary(directory: &Path) -> io::Result<NamedTempFile> {
    #[cfg_attr(not(unix), expect(unused_mut))]
    let mut builder = temporary_name();
    #[cfg(unix)]
    builder.permissions(std::os::unix::fs::PermissionsExt::from_mode(0o666));
    builder.tempfile_in(directory)
}

/// 打开应用自己的文件，没有就新建。
pub(crate) fn open_or_create() -> OpenOptions {
    let mut options = File::options();
    options.create(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options
}

fn temporary_name<'a>() -> tempfile::Builder<'a, 'a> {
    let mut builder = tempfile::Builder::new();
    builder.prefix(".amai-").suffix(".tmp");
    builder
}

fn directory(path: &Path) -> io::Result<&Path> {
    path.parent().ok_or_else(|| io::ErrorKind::InvalidInput.into())
}

/// 建立只有当前用户能进的目录，连同缺少的上级。已经存在的目录不改动。
pub(crate) fn create_private_directory(path: &Path) -> io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replacing_leaves_one_private_file() {
        let directory = tempfile::tempdir().unwrap();
        let target = directory.path().join("settings.json");
        std::fs::write(&target, "old").unwrap();
        replace(&target, b"new").unwrap();
        replace_durably(&target, b"newer").unwrap();
        assert_eq!(std::fs::read(&target).unwrap(), b"newer");
        assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 1);
        #[cfg(unix)]
        assert_eq!(mode(&target), 0o600);
    }

    #[test]
    fn a_failed_write_keeps_the_previous_file() {
        let directory = tempfile::tempdir().unwrap();
        // 目标是一个非空目录：换不上去。
        let target = directory.path().join("occupied");
        std::fs::create_dir(&target).unwrap();
        std::fs::write(target.join("inside"), "kept").unwrap();
        assert!(replace(&target, b"new").is_err());
        assert_eq!(std::fs::read(target.join("inside")).unwrap(), b"kept");
        assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 1);
    }

    #[test]
    fn a_file_in_use_is_replaced_once_it_is_free() {
        let directory = tempfile::tempdir().unwrap();
        let target = directory.path().join("settings.json");
        std::fs::write(&target, "old").unwrap();
        let mut reading = File::options();
        reading.read(true);
        // 不允许别人改名或删除，与杀毒程序打开文件的方式相同。
        #[cfg(windows)]
        std::os::windows::fs::OpenOptionsExt::share_mode(&mut reading, 1);
        let scanner = reading.open(&target).unwrap();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                sleep(Duration::from_millis(200));
                drop(scanner);
            });
            replace(&target, b"new").unwrap();
        });
        assert_eq!(std::fs::read(&target).unwrap(), b"new");
        assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 1);
    }

    #[cfg(unix)]
    #[test]
    fn files_in_the_users_folder_keep_their_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let directory = tempfile::tempdir().unwrap();
        let (new, existing) = (directory.path().join("new.md"), directory.path().join("existing.md"));
        std::fs::write(&existing, "old").unwrap();
        std::fs::set_permissions(&existing, PermissionsExt::from_mode(0o640)).unwrap();
        replace_shared(&new, b"new").unwrap();
        replace_shared(&existing, b"new").unwrap();
        let plain = directory.path().join("plain");
        std::fs::write(&plain, "").unwrap();
        assert_eq!((mode(&new), mode(&existing)), (mode(&plain), 0o640));
    }

    #[cfg(unix)]
    #[test]
    fn private_directories_include_the_missing_parents() {
        let directory = tempfile::tempdir().unwrap();
        let nested = directory.path().join("a/b");
        create_private_directory(&nested).unwrap();
        create_private_directory(&nested).unwrap();
        assert_eq!((mode(&nested), mode(&directory.path().join("a"))), (0o700, 0o700));
    }

    #[cfg(unix)]
    fn mode(path: &Path) -> u32 {
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(path).unwrap().permissions().mode() & 0o777
    }
}
