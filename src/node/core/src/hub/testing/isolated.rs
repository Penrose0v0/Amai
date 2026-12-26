//! 隔离启动的真实 Hub。
//!
//! 数据、配置、凭据与 HOME 都在自己的临时目录里，用完一起删掉；不读写这台设备上正式的实例，也不碰系统的凭据存储。

use std::fs::{self, File};
use std::io;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use tokio::time::Instant;

use super::local_endpoint;
use crate::hub::HubClient;
use crate::hub::auth::{LocalTokenAuthenticator, PairingCode};
use crate::hub::endpoint::{HostPort, RemoteHubAddress, seen_address};
use crate::instance::LocalEndpoint;

/// `amai-hub` 程序的路径。没有设置时，需要真实 Hub 的测试跳过。
pub const HUB_BINARY: &str = "AMAI_HUB_BIN";

pub struct IsolatedHub {
    binary: PathBuf,
    address: HostPort,
    process: Option<Child>,
    directory: tempfile::TempDir,
}

/// 登记一台设备要的东西（`amai-hub pair` 给的）。
#[derive(Clone, Debug)]
pub struct Invitation {
    pub address: RemoteHubAddress,
    pub code: PairingCode,
}

impl Invitation {
    /// 读 `amai-hub pair --json` 的输出。Hub 监听的地址不止一个时取第一个；`address` 指定用别的。
    pub fn parse(json: &str, address: Option<&HostPort>) -> Option<Self> {
        #[derive(serde::Deserialize)]
        struct Printed {
            pairing_code: String,
            fingerprint: String,
            #[serde(default)]
            addresses: Vec<String>,
        }
        let printed: Printed = serde_json::from_str(json).ok()?;
        let address = address.cloned().or_else(|| printed.addresses.first()?.parse().ok())?;
        let address = RemoteHubAddress { address, fingerprint: printed.fingerprint.parse().ok()? };
        Some(Self { address, code: PairingCode::new(printed.pairing_code) })
    }
}

impl IsolatedHub {
    pub fn binary() -> Option<PathBuf> {
        std::env::var_os(HUB_BINARY).filter(|path| !path.is_empty()).map(PathBuf::from)
    }

    /// 启动并等到可以调用。监听一个回环端口（TLS）与同机的端点。
    pub async fn launch(binary: impl Into<PathBuf>) -> io::Result<Self> {
        let directory = tempfile::Builder::new().prefix("amai-hub-").tempdir()?;
        fs::create_dir(directory.path().join("home"))?;
        fs::write(directory.path().join("hub.toml"), "")?;
        // 固定下来，重新启动之后设备用原来的地址还能连上。
        let address = format!("127.0.0.1:{}", free_port()?).parse().map_err(io::Error::other)?;
        let mut hub = Self { binary: binary.into(), address, process: None, directory };
        hub.start().await?;
        Ok(hub)
    }

    /// 在 [`kill`](Self::kill) 之后用同样的数据再启动。
    pub async fn start(&mut self) -> io::Result<()> {
        let log_path = self.directory.path().join("hub.log");
        let log = File::options().create(true).append(true).open(&log_path)?;
        let mut command = self.amai_hub("serve");
        command
            .args(["--listen", &self.address.to_string()])
            .args(["--memory-generation=off", "--mcp-listen", "off", "--log-level", "warn", "--exit-with-parent"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(log);
        let process = self.process.insert(command.spawn()?);

        // Hub 先准备好一切才开始监听网络：能完成握手就是可以用了。
        let deadline = Instant::now() + Duration::from_secs(60);
        while seen_address(self.address.clone(), Duration::from_secs(2)).await.is_err() {
            if !matches!(process.try_wait(), Ok(None)) || Instant::now() > deadline {
                self.kill();
                let log = fs::read_to_string(&log_path).unwrap_or_default();
                return Err(io::Error::other(format!("amai-hub did not start:\n{log}")));
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        Ok(())
    }

    /// 直接杀掉，不收尾。
    pub fn kill(&mut self) {
        if let Some(mut process) = self.process.take() {
            let _ = process.kill();
            let _ = process.wait();
        }
    }

    pub fn address(&self) -> &HostPort {
        &self.address
    }

    #[cfg(unix)]
    pub fn socket(&self) -> PathBuf {
        self.directory.path().join("h.sock")
    }

    /// 同机的端点。临时目录的名字不重复，管道的名字也就不会与别的 Hub 相同。
    pub fn endpoint(&self) -> LocalEndpoint {
        #[cfg(unix)]
        return LocalEndpoint::Socket(self.socket());
        #[cfg(windows)]
        return LocalEndpoint::Pipe(format!(
            r"\\.\pipe\{}",
            self.directory.path().file_name().unwrap_or_default().display()
        ));
    }

    pub fn data_directory(&self) -> PathBuf {
        self.directory.path().join("hub")
    }

    /// 经同机的端点、用引导令牌的客户端：Hub 自己的管理身份，`sensor` 与 `owner` 两种角色都有。
    pub fn local(&self) -> HubClient {
        let token = LocalTokenAuthenticator::new(&self.data_directory());
        HubClient::new(local_endpoint(&self.endpoint()), std::sync::Arc::new(token))
    }

    /// 一次性配对码，以及经网络连接它要用的地址与指纹。
    pub async fn invite(&self, roles: &[&str]) -> io::Result<Invitation> {
        let printed = self.command("pair", &["--json", "--roles", &roles.join(",")]).await?;
        Invitation::parse(&printed, Some(&self.address)).ok_or_else(|| io::ErrorKind::InvalidData.into())
    }

    /// 对运行中的这个 Hub 执行 `amai-hub <name> <arguments>`，返回标准输出。
    pub async fn command(&self, name: &str, arguments: &[&str]) -> io::Result<String> {
        let mut command = tokio::process::Command::from(self.amai_hub(name));
        let output = command.args(arguments).stdin(Stdio::null()).output().await?;
        if output.status.success() {
            Ok(String::from_utf8_lossy(&output.stdout).into_owned())
        } else {
            Err(io::Error::other(String::from_utf8_lossy(&output.stderr).into_owned()))
        }
    }

    fn amai_hub(&self, name: &str) -> Command {
        let path = |name: &str| self.directory.path().join(name);
        let mut command = Command::new(&self.binary);
        // 继承来的设置或用户目录会让它找到正式的实例。
        for (variable, _) in std::env::vars_os().filter(|(name, _)| name.to_string_lossy().starts_with("AMAI_")) {
            command.env_remove(variable);
        }
        for home in ["HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA"] {
            command.env(home, path("home"));
        }
        command.env("AMAI_HUB_SECRETS", "file").env("AMAI_HUB_BACKUP_DIR", "off").arg(name);
        command.arg("--config").arg(path("hub.toml")).arg("--data-dir").arg(self.data_directory());
        command.arg("--socket").arg(self.endpoint().as_os_str());
        command
    }
}

/// 现在没有人用的回环端口。
///
/// 不用系统临时分配的那一段：从这里放开到 Hub 开始监听，以及重新启动的空当里，它会被任意一条连接用掉。
pub fn free_port() -> io::Result<u16> {
    const FIRST: u16 = 20_000;
    const COUNT: u16 = 12_000;
    let mut candidates = std::iter::repeat_with(|| FIRST + (uuid::Uuid::new_v4().as_u128() % u128::from(COUNT)) as u16);
    let is_free = |port: &u16| std::net::TcpListener::bind(("127.0.0.1", *port)).is_ok();
    candidates.by_ref().take(100).find(is_free).ok_or_else(|| io::ErrorKind::AddrInUse.into())
}

impl Drop for IsolatedHub {
    /// 目录在这之后才删掉：那时进程已经退出，不会再往里写。
    fn drop(&mut self) {
        self.kill();
    }
}
