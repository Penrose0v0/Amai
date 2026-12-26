//! 写文件的共同做法。
//!
//! 先写到同一目录里的临时文件，再换到目标位置：写到一半失败、进程被杀时，原来的文件还是完整的。
//! 新文件只有当前用户能读写（Unix 上是 0600）；Windows 上由用户目录的访问控制保证，不另设。

use std::io::{self, Write};
use std::path::Path;

/// 换掉（或新建）一个文件。能重新生成的内容用它。
pub(crate) fn replace(path: &Path, contents: &[u8]) -> io::Result<()> {
    write(path, contents, false)
}

/// 与 [`replace`] 相同，另外等内容真正写进磁盘：断电之后也不会剩下一个空文件。设置一类丢了就没有的内容用它。
pub(crate) fn replace_durably(path: &Path, contents: &[u8]) -> io::Result<()> {
    write(path, contents, true)
}

fn write(path: &Path, contents: &[u8], durable: bool) -> io::Result<()> {
    let directory = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let mut temporary = tempfile::Builder::new().prefix(".amai-").suffix(".tmp").tempfile_in(directory)?;
    temporary.write_all(contents)?;
    if durable {
        temporary.as_file().sync_all()?;
    }
    temporary.persist(path)?;
    Ok(())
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
