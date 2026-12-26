//! 隔离启动的真实 Hub：集成测试与 `amai-node-probe hub-check` 用。
//!
//! 数据、配置、凭据与 HOME 都在自己的临时目录里，用完一起删掉；不读写这台设备上正式的实例，也不碰系统的凭据存储。

use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use http::{HeaderMap, Method};
use tokio::time::Instant;

use super::auth::{LocalTokenAuthenticator, PairingCode};
use super::client::ClientInfo;
use super::endpoint::{HostPort, RemoteHubAddress};
use super::errors::{HubCallError, HubError, HubTransportError};
use super::{HubClient, HubEndpoint};

/// `amai-hub` 程序的路径。没有设置时，需要真实 Hub 的测试跳过。
pub const HUB_BINARY: &str = "AMAI_HUB_BIN";

pub struct IsolatedHub {
    binary: PathBuf,
    address: HostPort,
    process: Option<Child>,
    // 最后释放：删掉目录之前，进程已经退出（见 `Drop`）。
    directory: tempfile::TempDir,
}

/// 登记一台设备要的东西（同 `amai-hub pair`）。
#[derive(Clone, Debug)]
pub struct Invitation {
    pub address: RemoteHubAddress,
    pub code: PairingCode,
}

impl IsolatedHub {
    pub fn binary() -> Option<PathBuf> {
        std::env::var_os(HUB_BINARY).filter(|path| !path.is_empty()).map(PathBuf::from)
    }

    /// 启动并等到可以调用。监听一个回环端口（TLS）与一个 Unix socket。
    pub async fn launch(binary: impl Into<PathBuf>) -> io::Result<Self> {
        let directory = tempfile::Builder::new().prefix("amai-hub-").tempdir()?;
        fs::create_dir(directory.path().join("home"))?;
        fs::write(directory.path().join("hub.toml"), "")?;
        // 系统分配的空闲端口：取得之后就放开，随后由 Hub 监听。固定下来，重新启动之后设备用原来的地址还能连上。
        let port = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?.port();
        let address = format!("127.0.0.1:{port}").parse().map_err(io::Error::other)?;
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
        self.process = Some(command.spawn()?);

        let probe = self.local().with_timeout(Duration::from_secs(2));
        let deadline = Instant::now() + Duration::from_secs(60);
        while probe.hello(&ClientInfo { version: "test".into(), platform: "test" }).await.is_err() {
            let exited = self.process.as_mut().is_none_or(|process| !matches!(process.try_wait(), Ok(None)));
            if exited || Instant::now() > deadline {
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

    pub fn socket(&self) -> PathBuf {
        self.directory.path().join("h.sock")
    }

    pub fn data_directory(&self) -> PathBuf {
        self.directory.path().join("hub")
    }

    /// 经 Unix socket、用引导令牌的客户端：Hub 自己的管理身份，`sensor` 与 `owner` 两种角色都有。
    pub fn local(&self) -> HubClient {
        let token = LocalTokenAuthenticator::new(&self.data_directory());
        HubClient::new(HubEndpoint::UnixSocket(self.socket()), Arc::new(token))
    }

    /// 一次性配对码，以及经网络连接它要用的地址与指纹。
    pub async fn invite(&self, roles: &[&str]) -> Result<Invitation, HubError> {
        #[derive(serde::Deserialize)]
        struct Issued {
            pairing_code: String,
            fingerprint: String,
        }
        let body = Bytes::from(serde_json::json!({ "roles": roles }).to_string());
        let path = "/v1/admin/pairing-codes";
        let reply = self.local().http(Method::POST, path, HeaderMap::new(), body, None).await?;
        if !reply.status().is_success() {
            return Err(HubCallError::from_http(reply.status(), reply.body()).into());
        }
        let malformed = HubTransportError::Malformed("pairing code");
        let issued: Issued = serde_json::from_slice(reply.body()).map_err(|_| malformed.clone())?;
        let address = RemoteHubAddress::parse(&self.address.to_string(), &issued.fingerprint).map_err(|_| malformed)?;
        Ok(Invitation { address, code: PairingCode::new(issued.pairing_code) })
    }

    /// 运行 `amai-hub <arguments>`，返回标准输出。
    pub async fn command(&self, arguments: &[&str]) -> io::Result<String> {
        let (name, rest) = arguments.split_first().ok_or(io::ErrorKind::InvalidInput)?;
        let mut command = tokio::process::Command::from(self.amai_hub(name));
        let output = command.args(rest).stdin(Stdio::null()).output().await?;
        if output.status.success() {
            Ok(String::from_utf8_lossy(&output.stdout).into_owned())
        } else {
            Err(io::Error::other(String::from_utf8_lossy(&output.stderr).into_owned()))
        }
    }

    /// 环境从空的开始：继承来的 `AMAI_HUB_*` 或 HOME 会让它找到正式的实例。
    fn amai_hub(&self, name: &str) -> Command {
        let path = |name: &str| -> PathBuf { self.directory.path().join(name) };
        let mut command = Command::new(&self.binary);
        command.env_clear().env("HOME", path("home")).env("AMAI_HUB_SECRETS", "file").env("AMAI_HUB_BACKUP_DIR", "off");
        command.arg(name);
        for (flag, value) in
            [("--config", path("hub.toml")), ("--data-dir", self.data_directory()), ("--socket", self.socket())]
        {
            command.arg(flag).arg(value);
        }
        command
    }

    /// 这个 Hub 的全部文件所在的目录。
    pub fn directory(&self) -> &Path {
        self.directory.path()
    }
}

impl Drop for IsolatedHub {
    fn drop(&mut self) {
        self.kill();
    }
}
