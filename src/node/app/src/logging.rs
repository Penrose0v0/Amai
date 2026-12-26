//! 应用的日志：数据目录下的 `logs/node.log`，大小有上限。
//!
//! 只记类别、数量与位置；窗口标题、文字、路径中的用户内容不进日志（各模块自己遵守）。

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use tracing_subscriber::EnvFilter;

/// 改变详细程度的环境变量，写法同 `RUST_LOG`。
const FILTER: &str = "AMAI_LOG";
/// 依赖的日志只留警告：窗口与网页视图的库在 info 里会带上标题与地址。
const DEFAULT_FILTER: &str =
    "warn,amai_node_core=info,amai_node_platform=info,amai_node_app=info,hub=info,perception=info";

/// 到这么大时换一个新的，只留上一个。
const MAX_BYTES: u64 = 5 << 20;

/// 从现在起写到 `directory`。写不进去时照常运行，只是没有日志。
pub fn start(directory: &Path) -> io::Result<()> {
    let log = RotatingFile::open(directory.join("node.log"), MAX_BYTES)?;
    let wanted = std::env::var(FILTER).ok().filter(|filter| !filter.is_empty());
    let filter = wanted.and_then(|filter| EnvFilter::try_new(filter).ok());
    let filter = filter.unwrap_or_else(|| EnvFilter::new(DEFAULT_FILTER));
    let output = tracing_subscriber::fmt().with_ansi(false).with_env_filter(filter).with_writer(Mutex::new(log));
    output.try_init().map_err(io::Error::other)
}

/// 只往后追加、大小有上限的文件。
struct RotatingFile {
    path: PathBuf,
    file: File,
    written: u64,
    limit: u64,
}

impl RotatingFile {
    fn open(path: PathBuf, limit: u64) -> io::Result<Self> {
        let file = append(&path)?;
        Ok(Self { written: file.metadata()?.len(), path, file, limit })
    }

    fn rotate(&mut self) -> io::Result<()> {
        let mut previous = self.path.clone().into_os_string();
        previous.push(".1");
        fs::rename(&self.path, previous)?;
        self.file = append(&self.path)?;
        self.written = 0;
        Ok(())
    }
}

/// 只有本人可读：日志里有用户用了哪些功能。
fn append(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

impl Write for RotatingFile {
    /// 一行一次交来，不会把一行分在两个文件里。
    fn write(&mut self, line: &[u8]) -> io::Result<usize> {
        if self.written >= self.limit {
            // 换不成（例如 Windows 上别的程序正打开着它）时继续写在原来的里，过一阵再试。
            if self.rotate().is_err() {
                self.written = self.limit / 2;
            }
        }
        let written = self.file.write(line)?;
        self.written += written as u64;
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_log_never_grows_without_bound() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("node.log");
        for _ in 0..2 {
            // 重新启动之后接着写在后面，大小从已有的算起。
            let mut log = RotatingFile::open(path.clone(), 100).unwrap();
            for number in 0..25 {
                writeln!(log, "line {number:04}").unwrap();
            }
        }
        let read = |name: &str| fs::read_to_string(directory.path().join(name)).unwrap();
        let (current, previous) = (read("node.log"), read("node.log.1"));
        assert_eq!(fs::read_dir(directory.path()).unwrap().count(), 2);
        assert!(current.len() < 110 && previous.len() < 110, "{} {}", current.len(), previous.len());
        assert!(format!("{previous}{current}").ends_with("line 0023\nline 0024\n"));
        assert!(current.lines().chain(previous.lines()).all(|line| line.len() == 9));
    }
}
