//! 用 Homebrew 更新应用自己（docs/release.md）。
//!
//! 应用不下载、也不替换自己的文件：用户确认之后先正常退出，由一个独立的 shell 运行 `brew upgrade --cask amai`，再重新打开应用。
//! 不能在应用里等它做完——升级会让正在运行的应用退出。结果写在临时目录里，重新打开之后读出来。

use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde::{Deserialize, Serialize};

use super::is_newer;
use crate::files;
use crate::instance::Instance;

/// 参数依次为 brew、日志文件、结果文件、open 命令、应用的路径。作为位置参数传入，不拼进脚本，路径里有引号也没有关系。
///
/// 先等应用退出，再升级；无论成败都重新打开应用（失败时打开的是原来的版本，由它说明原因）。
/// 输出写进文件而不是管道：那时应用已经退出，没有进程读管道。
const SCRIPT: &str = r#"sleep 1
"$1" upgrade --cask amai >"$2" 2>&1
printf '%s' "$?" >"$3"
"$4" "$5"
"#;

/// 能升级这份应用的 Homebrew。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Homebrew {
    brew: PathBuf,
}

impl Homebrew {
    /// 正在运行的这份应用（`bundle` 是 `.app` 的路径）由 Homebrew 安装时返回它。
    /// 开发构建与手动下载的副本不能用 brew 升级。
    pub fn managing(bundle: &Path, home: &Path) -> Option<Self> {
        let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].map(PathBuf::from).into_iter().find(|brew| {
            brew.metadata().is_ok_and(|metadata| metadata.is_file() && metadata.permissions().mode() & 0o111 != 0)
        })?;
        Self::at(brew, bundle, home)
    }

    fn at(brew: PathBuf, bundle: &Path, home: &Path) -> Option<Self> {
        let applications = [PathBuf::from("/Applications"), home.join("Applications")];
        let is_installed = bundle.parent().is_some_and(|parent| applications.iter().any(|folder| folder == parent));
        let prefix = brew.parent()?.parent()?;
        (is_installed && prefix.join("Caskroom/amai").exists()).then_some(Self { brew })
    }

    /// 记下升级前的状态并启动升级。调用方随后要立即退出应用。
    pub fn launch(&self, record: &UpgradeRecord, bundle: &Path, running: &str, target: &str) -> io::Result<()> {
        record.begin(&Pending { from_version: running.to_owned(), target_version: target.to_owned() })?;
        // 从 Finder 启动的应用只有最小的 PATH；brew 还要调用 git、curl 等。
        let directory = self.brew.parent().unwrap_or(Path::new("/")).display();
        Command::new("/bin/sh")
            .args(["-c", SCRIPT, "amai-update"])
            .args([&self.brew, &record.log(), &record.exit_code(), Path::new("/usr/bin/open"), bundle])
            .env("PATH", format!("{directory}:/usr/bin:/bin:/usr/sbin:/sbin"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        tracing::info!(target, "upgrade started");
        Ok(())
    }
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Pending {
    from_version: String,
    target_version: String,
}

/// 上一次升级的结果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UpgradeOutcome {
    Succeeded,
    Failed {
        target: String,
        /// brew 输出的最后几行，可能为空。
        detail: String,
    },
}

/// 一次升级的记录，放在用户的临时目录里：应用重新打开之后还在，之后由系统清理。
#[derive(Clone, Debug)]
pub struct UpgradeRecord {
    directory: PathBuf,
}

impl UpgradeRecord {
    pub fn new(temporary_directory: &Path, instance: &Instance) -> Self {
        Self { directory: temporary_directory.join(format!("{}-update", instance.short_name())) }
    }

    fn pending(&self) -> PathBuf {
        self.directory.join("pending.json")
    }

    fn exit_code(&self) -> PathBuf {
        self.directory.join("exit-code")
    }

    fn log(&self) -> PathBuf {
        self.directory.join("brew.log")
    }

    fn begin(&self, pending: &Pending) -> io::Result<()> {
        self.clear();
        files::create_private_directory(&self.directory)?;
        files::replace(&self.pending(), &serde_json::to_vec(pending)?)
    }

    fn clear(&self) {
        if let Err(error) = std::fs::remove_dir_all(&self.directory)
            && error.kind() != io::ErrorKind::NotFound
        {
            tracing::warn!(kind = ?error.kind(), "the previous upgrade record could not be removed");
        }
    }

    /// 读出上一次升级的结果并删掉记录。没有升级过时为 `None`。
    pub fn take_outcome(&self, running: &str) -> Option<UpgradeOutcome> {
        let pending = std::fs::read(self.pending()).ok().and_then(|data| serde_json::from_slice::<Pending>(&data).ok());
        let outcome = pending.map(|pending| {
            let exit_code = std::fs::read_to_string(self.exit_code()).ok();
            let log = std::fs::read(self.log()).unwrap_or_default();
            outcome(pending, exit_code.as_deref(), &String::from_utf8_lossy(&log), running)
        });
        self.clear();
        outcome
    }
}

/// 没有退出码说明脚本没跑完；退出码是 0 但版本没有变新（例如 tap 里还没有新版本）也是失败。
fn outcome(pending: Pending, exit_code: Option<&str>, log: &str, running: &str) -> UpgradeOutcome {
    if exit_code.is_some_and(|code| code.trim() == "0") && !is_newer(&pending.target_version, running) {
        return UpgradeOutcome::Succeeded;
    }
    let lines: Vec<&str> = log.lines().map(str::trim).filter(|line| !line.is_empty()).collect();
    let detail = lines[lines.len().saturating_sub(3)..].join("\n");
    UpgradeOutcome::Failed { target: pending.target_version, detail }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_copy_in_applications_with_a_caskroom_entry_is_managed() {
        let directory = tempfile::tempdir().unwrap();
        let (brew, home) = (directory.path().join("bin/brew"), Path::new("/Users/someone"));
        let managed = |bundle: &str| Homebrew::at(brew.clone(), Path::new(bundle), home).is_some();
        assert!(!managed("/Applications/Amai.app"));
        std::fs::create_dir_all(directory.path().join("Caskroom/amai")).unwrap();
        assert!(managed("/Applications/Amai.app"));
        assert!(managed("/Users/someone/Applications/Amai.app"));
        assert!(!managed("/Users/someone/Amai/.build/Amai.app"));
        assert!(!managed("/Users/someone/Downloads/Amai.app"));
    }

    fn executable(path: &Path, body: &str) {
        std::fs::write(path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(path, PermissionsExt::from_mode(0o755)).unwrap();
    }

    /// 用假的 brew 与 open 实际运行脚本。
    #[test]
    fn the_script_records_the_result_and_reopens_the_app() {
        for exit in [0, 1] {
            let directory = tempfile::tempdir().unwrap();
            let file = |name: &str| directory.path().join(name);
            let (brew, open, log, exit_code) = (file("brew"), file("open"), file("brew log.txt"), file("exit code"));
            executable(&brew, &format!("echo \"args: $*\"\necho 'Error: something went wrong' >&2\nexit {exit}"));
            executable(&open, &format!("echo \"$1\" > '{}'", file("opened").display()));
            let bundle = "/Applications/Amai \"test\".app";
            let status = Command::new("/bin/sh")
                .args(["-c", SCRIPT, "amai-update"])
                .args([&brew, &log, &exit_code, &open, Path::new(bundle)])
                .status()
                .unwrap();
            assert!(status.success());
            assert_eq!(std::fs::read_to_string(&exit_code).unwrap(), exit.to_string());
            let output = std::fs::read_to_string(&log).unwrap();
            assert!(output.contains("args: upgrade --cask amai") && output.contains("Error: something went wrong"));
            assert_eq!(std::fs::read_to_string(file("opened")).unwrap().trim_end(), bundle);
        }
    }

    #[test]
    fn success_needs_exit_code_zero_and_a_new_enough_version() {
        let judge = |exit_code, log, running| {
            let pending = Pending { from_version: "0.1.0".into(), target_version: "0.2.0".into() };
            outcome(pending, exit_code, log, running)
        };
        let failed = |detail: &str| UpgradeOutcome::Failed { target: "0.2.0".into(), detail: detail.into() };
        assert_eq!(judge(Some("0"), "", "0.2.0"), UpgradeOutcome::Succeeded);
        assert_eq!(judge(Some("0\n"), "", "0.2.1"), UpgradeOutcome::Succeeded);
        assert_eq!(judge(Some("0"), "Warning: Not upgrading amai\n", "0.1.0"), failed("Warning: Not upgrading amai"));
        assert_eq!(judge(None, "", "0.1.0"), failed(""));
        let log = "==> Upgrading 1 outdated package\n\nline a\nline b\nError: Download failed\n";
        assert_eq!(judge(Some("1"), log, "0.1.0"), failed("line a\nline b\nError: Download failed"));
    }

    #[test]
    fn the_record_is_read_once_and_belongs_to_one_instance() {
        let directory = tempfile::tempdir().unwrap();
        let record = UpgradeRecord::new(directory.path(), &Instance::official());
        assert_eq!(record.take_outcome("0.5.0"), None);

        // 正在运行的版本写下的格式：更新到这个版本时，结果由它来读。
        std::fs::create_dir(directory.path().join("amai-update")).unwrap();
        std::fs::write(record.pending(), r#"{"targetVersion":"0.6.0","fromVersion":"0.5.0"}"#).unwrap();
        std::fs::write(record.exit_code(), "0").unwrap();
        assert_eq!(UpgradeRecord::new(directory.path(), &Instance::dev()).take_outcome("0.6.0"), None);
        assert_eq!(record.take_outcome("0.6.0"), Some(UpgradeOutcome::Succeeded));
        assert_eq!(record.take_outcome("0.6.0"), None);

        record.begin(&Pending { from_version: "0.6.0".into(), target_version: "0.7.0".into() }).unwrap();
        assert_eq!(
            record.take_outcome("0.6.0"),
            Some(UpgradeOutcome::Failed { target: "0.7.0".into(), detail: String::new() })
        );
    }
}
