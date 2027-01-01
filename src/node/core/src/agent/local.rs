//! 装在这台设备上的 Agent：程序、数据目录与后台服务。服务由 `amai-agent service` 交给系统（macOS 上是 launchd），
//! 与应用的进程无关：退出应用之后它照常运行（定时任务、其他设备的连接）。
//!
//! 应用只管它自己安装的那一份程序（`<数据目录>/bin/amai-agent`）。用户自己另外安装的，这里只连接，不更新也不停止。

use std::cmp::Ordering;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::LazyLock;
use std::time::Duration;

use regex::Regex;
use tokio::process::Command;

use super::endpoint::AgentEndpoint;
use crate::files;
use crate::instance::Instance;

/// 配置里没有写监听地址时 Agent 用的端口。
const STANDARD_PORT: u16 = 7717;

const VERSION_LIMIT: Duration = Duration::from_secs(10);
const SHELL_LIMIT: Duration = Duration::from_secs(5);
/// 停下旧的最多要半分钟。
const INSTALL_LIMIT: Duration = Duration::from_secs(90);
const UNINSTALL_LIMIT: Duration = Duration::from_secs(60);

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum LocalAgentError {
    /// 没有附带 Agent 的程序（从源码构建时可以没有）。
    #[error("the agent is not bundled")]
    NotBundled,
    /// 没有成功；程序给出的最后一行说明（英文）。可能有路径，不写进日志。
    #[error("the agent's program failed")]
    Failed(String),
}

impl From<io::Error> for LocalAgentError {
    fn from(error: io::Error) -> Self {
        Self::Failed(error.to_string())
    }
}

#[derive(Clone, Debug)]
pub struct LocalAgent {
    /// 它的数据目录。
    pub home: PathBuf,
    /// 随应用附带的程序。
    pub bundled: Option<PathBuf>,
    /// 第一次安装时用的端口；已经有配置文件时以它为准。
    pub port: u16,
    /// 用户的登录 shell 与主目录，用来找出用户在终端里用的 PATH。
    pub shell: PathBuf,
    pub user_home: PathBuf,
}

impl LocalAgent {
    /// 这个安装用的那一份：数据目录与端口各实例不同（[`Instance::agent_directory_name`]），互不影响。
    pub fn of_instance(instance: &Instance, user_home: &Path, bundled: Option<PathBuf>, shell: PathBuf) -> Self {
        Self {
            home: user_home.join(instance.agent_directory_name()),
            bundled,
            port: instance.agent_port(),
            shell,
            user_home: user_home.to_owned(),
        }
    }

    pub fn is_bundled(&self) -> bool {
        self.bundled.is_some()
    }

    fn program(&self) -> PathBuf {
        self.home.join("bin").join("amai-agent")
    }

    fn config_file(&self) -> PathBuf {
        self.home.join("config.toml")
    }

    /// 由应用安装过。
    pub fn is_installed(&self) -> bool {
        self.program().exists()
    }

    pub fn endpoint(&self) -> AgentEndpoint {
        AgentEndpoint::Local { port: self.current_port(), token_file: self.home.join("credentials").join("api-token") }
    }

    fn current_port(&self) -> u16 {
        static LISTEN: LazyLock<Regex> =
            LazyLock::new(|| Regex::new(r#"(?m)^[ \t]*listen[ \t]*=[ \t]*["'][^"'\n]*:(\d+)["']"#).unwrap());
        let Ok(config) = fs::read_to_string(self.config_file()) else { return self.port };
        let port = LISTEN.captures(&config).and_then(|found| found[1].parse().ok());
        port.unwrap_or(STANDARD_PORT)
    }

    /// 放好附带的程序，启动后台服务。已经装过时换成附带的版本，重新启动。
    pub async fn install(&self) -> Result<(), LocalAgentError> {
        let bundled = self.bundled.clone().ok_or(LocalAgentError::NotBundled)?;
        let this = self.clone();
        let placed = tokio::task::spawn_blocking(move || this.place(&bundled)).await;
        placed.map_err(io::Error::from)??;
        let path = user_path(&self.shell, &self.user_home, SHELL_LIMIT).await;
        self.service("install", Some(&path), INSTALL_LIMIT).await
    }

    fn place(&self, bundled: &Path) -> io::Result<()> {
        let program = self.program();
        let directory = program.parent().expect("it is in the data directory");
        files::create_private_directory(directory)?;
        // 写一份新的而不是复制文件：不带上下载时的隔离标记。换名替换，正在运行的旧程序不受影响。
        let mut fresh = tempfile::Builder::new();
        fresh.prefix(".amai-agent.");
        #[cfg(unix)]
        fresh.permissions(std::os::unix::fs::PermissionsExt::from_mode(0o700));
        let mut fresh = fresh.tempfile_in(directory)?;
        io::copy(&mut fs::File::open(bundled)?, &mut fresh)?;
        #[cfg(unix)]
        fresh.as_file().set_permissions(std::os::unix::fs::PermissionsExt::from_mode(0o755))?;
        fresh.persist(&program).map_err(|error| error.error)?;
        let config = self.config_file();
        if self.port != STANDARD_PORT && !config.exists() {
            files::replace(&config, format!("[server]\nlisten = \"127.0.0.1:{}\"\n", self.port).as_bytes())?;
        }
        Ok(())
    }

    /// 停下后台服务；程序与数据留着。
    pub async fn stop(&self) -> Result<(), LocalAgentError> {
        self.service("uninstall", None, UNINSTALL_LIMIT).await
    }

    async fn service(&self, action: &str, path: Option<&str>, limit: Duration) -> Result<(), LocalAgentError> {
        let mut command = Command::new(self.program());
        command.arg("--home").arg(&self.home).args(["service", action]);
        if let Some(path) = path {
            command.env("PATH", path);
        }
        run(command, limit).await.map(drop)
    }

    /// 应用更新之后，后台服务里的还是旧程序：换成新的。不换回更旧的版本，它可能读不了现在的数据。
    pub async fn update(&self) -> Result<(), LocalAgentError> {
        let Some(bundled) = self.bundled.as_ref().filter(|_| self.is_installed()) else { return Ok(()) };
        let (old, new) = (version(&self.program()).await?, version(bundled).await?);
        if by_numbers(&old, &new) == Ordering::Less { self.install().await } else { Ok(()) }
    }
}

async fn version(program: &Path) -> Result<String, LocalAgentError> {
    let mut command = Command::new(program);
    command.arg("--version");
    let output = run(command, VERSION_LIMIT).await?;
    Ok(output.split_whitespace().last().unwrap_or_default().to_owned())
}

/// 比较两个版本：其中的数字按大小，其余按字符（`v0.2.0-9-g…` 在 `v0.2.0-10-g…` 之前）。
fn by_numbers(a: &str, b: &str) -> Ordering {
    let (mut a, mut b) = (a.as_bytes(), b.as_bytes());
    loop {
        match (a.first(), b.first()) {
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let (x, y) = (take_number(&mut a), take_number(&mut b));
                match x.len().cmp(&y.len()).then_with(|| x.cmp(y)) {
                    Ordering::Equal => {}
                    different => return different,
                }
            }
            (Some(x), Some(y)) if x == y => (a, b) = (&a[1..], &b[1..]),
            _ => return a.cmp(b),
        }
    }
}

/// 取走开头的数字，不要前面的零。
fn take_number<'a>(text: &mut &'a [u8]) -> &'a [u8] {
    let end = text.iter().position(|c| !c.is_ascii_digit()).unwrap_or(text.len());
    let (digits, rest) = text.split_at(end);
    *text = rest;
    &digits[digits.iter().position(|c| *c != b'0').unwrap_or(digits.len())..]
}

/// 用户在终端里用的 PATH：执行层运行命令时应该找得到同样的程序，而从访达启动的应用只有系统目录。
async fn user_path(shell: &Path, home: &Path, limit: Duration) -> String {
    /// 不少人把 PATH 写在交互式 shell 的配置里。它可能还打印别的，或者停下来等输入：只看有标记的一行，限时。
    const MARK: &str = "amai-path:";
    let mut command = Command::new(shell);
    command.args(["-ilc", &format!("echo; echo \"{MARK}$PATH\"")]);
    let output = run(command, limit).await.unwrap_or_default();
    match output.lines().rev().find_map(|line| line.strip_prefix(MARK)) {
        Some(path) => path.to_owned(),
        None => format!("/opt/homebrew/bin:/usr/local/bin:{}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin", home.display()),
    }
}

/// 运行到结束，返回它的输出。到时还没有结束就结束它。
async fn run(mut command: Command, limit: Duration) -> Result<String, LocalAgentError> {
    // 输出写进文件而不是管道：它留下的后台进程占着管道时，读取会一直等下去。
    let output = tempfile::NamedTempFile::new()?;
    // 两路输出共用一个写的位置，按先后接在一起。
    command.stdin(Stdio::null()).stdout(output.as_file().try_clone()?).stderr(output.as_file().try_clone()?);
    let mut child = command.spawn()?;
    let Ok(ended) = tokio::time::timeout(limit, child.wait()).await else {
        // 失败只说明它恰好在这时结束了。
        let _ = child.start_kill();
        return Err(LocalAgentError::Failed("timed out".into()));
    };
    let status = ended?;
    let text = String::from_utf8_lossy(&fs::read(output.path())?).into_owned();
    if status.success() {
        return Ok(text);
    }
    let last = text.lines().rev().find(|line| !line.trim().is_empty());
    Err(LocalAgentError::Failed(last.map_or_else(|| status.to_string(), str::to_owned)))
}

#[cfg(all(test, unix))]
mod tests {
    use std::os::unix::fs::PermissionsExt;

    use super::*;

    /// 一个可以执行的脚本。
    fn script(directory: &Path, name: &str, body: &str) -> PathBuf {
        let file = directory.join(name);
        fs::write(&file, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o755)).unwrap();
        file
    }

    /// 记下自己怎样被调用的"Agent"，不碰 launchd。
    fn agent(root: &Path, version: &str, then: &str) -> LocalAgent {
        let calls = root.join("calls");
        let body = format!(
            "[ \"$1\" = --version ] && echo 'amai-agent version {version}' && exit 0\n\
             echo \"{version} $* PATH=$PATH\" >> '{}'\n{then}",
            calls.display()
        );
        let bundled = script(root, &format!("bundled-{version}"), &body);
        LocalAgent {
            home: root.join("home"),
            bundled: Some(bundled),
            port: 7727,
            shell: "/bin/sh".into(),
            user_home: root.to_owned(),
        }
    }

    #[tokio::test]
    async fn installs_updates_to_newer_versions_only_and_stops() {
        let root = tempfile::tempdir().unwrap();
        let calls = || fs::read_to_string(root.path().join("calls")).unwrap_or_default();
        let calls = || calls().lines().map(str::to_owned).collect::<Vec<_>>();
        let old = agent(root.path(), "v0.2.0-9-gabc", "");
        let home = old.home.clone();
        assert!(!old.is_installed());
        let token_file = home.join("credentials/api-token");
        assert_eq!(old.endpoint(), AgentEndpoint::Local { port: 7727, token_file });
        // 没有装过：更新什么也不做。
        old.update().await.unwrap();
        assert!(calls().is_empty());

        old.install().await.unwrap();
        assert!(old.is_installed());
        let expected = format!("v0.2.0-9-gabc --home {} service install PATH=", home.display());
        assert!(calls()[0].starts_with(&expected) && calls()[0].contains("/usr/bin"), "{:?}", calls());
        assert!(fs::read_to_string(home.join("config.toml")).unwrap().contains("127.0.0.1:7727"));
        let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;
        assert_eq!((mode(&home), mode(&home.join("bin/amai-agent"))), (0o700, 0o755));

        let new = agent(root.path(), "v0.2.0-10-gabc", "");
        new.update().await.unwrap();
        new.update().await.unwrap();
        assert!(calls().len() == 2 && calls()[1].starts_with("v0.2.0-10-gabc --home"));
        // 附带的比装好的旧：不换。
        old.update().await.unwrap();
        old.stop().await.unwrap();
        assert!(calls().len() == 3 && calls()[2].contains("service uninstall") && new.is_installed());
        assert_eq!(fs::read_dir(home.join("bin")).unwrap().count(), 1);

        let none = LocalAgent { bundled: None, ..old };
        assert_eq!(none.install().await, Err(LocalAgentError::NotBundled));
        let broken = agent(root.path(), "v0.3.0", "echo first; echo 'Error: it does not start' >&2; exit 1");
        assert_eq!(broken.install().await, Err(LocalAgentError::Failed("Error: it does not start".into())));
    }

    #[test]
    fn the_configuration_decides_the_port() {
        let root = tempfile::tempdir().unwrap();
        let agent = LocalAgent {
            home: root.path().into(),
            bundled: None,
            port: 7727,
            shell: "/bin/sh".into(),
            user_home: root.path().into(),
        };
        assert_eq!(agent.current_port(), 7727);
        for (config, port) in [
            ("", 7717),
            ("[server]\nlisten = \"127.0.0.1:9000\"", 9000),
            ("# listen = \"127.0.0.1:9000\"", 7717),
            ("[server]\n  listen='localhost:8001' # note", 8001),
            ("listen = \"off\"", 7717),
            ("listen = \"127.0.0.1:99999\"", 7717),
        ] {
            fs::write(agent.config_file(), config).unwrap();
            assert_eq!(agent.current_port(), port, "{config}");
        }
    }

    #[tokio::test]
    async fn the_path_comes_from_the_users_shell_whatever_else_it_does() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        // 打印别的东西，留下后台进程。
        let body = "printf 'welcome'; sleep 5 & PATH=/mine:/usr/bin:/bin; eval \"$2\"; echo bye";
        let chatty = script(home, "chatty", body);
        assert_eq!(user_path(&chatty, home, SHELL_LIMIT).await, "/mine:/usr/bin:/bin");
        // `exec`：到时结束的就是它自己。
        let stuck = script(home, "stuck", "exec sleep 30");
        let start = std::time::Instant::now();
        assert!(user_path(&stuck, home, Duration::from_millis(300)).await.ends_with(":/usr/bin:/bin:/usr/sbin:/sbin"));
        assert!(start.elapsed() < Duration::from_secs(5));
        assert!(user_path(Path::new("/nonexistent"), home, SHELL_LIMIT).await.contains("/opt/homebrew/bin"));
    }

    #[test]
    fn versions_compare_by_their_numbers() {
        for (old, new) in
            [("v0.2.0-9-g1", "v0.2.0-10-g1"), ("v0.2.0", "v0.2.0-1-g1"), ("v0.9.9", "v0.10.0"), ("", "v1")]
        {
            assert_eq!((by_numbers(old, new), by_numbers(new, old)), (Ordering::Less, Ordering::Greater), "{old}");
        }
        assert_eq!(by_numbers("v0.02.0", "v0.2.0"), Ordering::Equal);
    }
}
