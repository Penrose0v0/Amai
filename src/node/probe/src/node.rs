//! 一个 Node 测试实例的目录：连接信息、设备身份、发件箱、进度。一个目录就是一台"设备"，几个实例互不相干。
//!
//! 布局与 Swift 版的验证工具相同：一个版本停下之后，另一个版本可以在同一个目录里接着跑。

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub::{HelloRequest, SessionServiceClient};
use amai_node_core::clock::{Clock, SystemClock};
use amai_node_core::hub::auth::{DeviceDescription, DeviceKeyAuthenticator, Enrollment, HubAuthenticator, PairingCode};
use amai_node_core::hub::endpoint::RemoteHubAddress;
use amai_node_core::hub::keys::DeviceKeyStore;
use amai_node_core::hub::{HubClient, HubEndpoint, HubError, MIN_HUB_PROTOCOL_VERSION, PROTOCOL_VERSION};
use amai_node_core::instance::{NodePaths, Os};
use amai_node_core::platform::{SecretStore, SecretStoreError};
use jiff::Timestamp;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{ProbeError, Result};

pub struct Node {
    directory: PathBuf,
}

/// 配对时记下的 Hub。
#[derive(Serialize, Deserialize)]
struct Connection {
    address: String,
    fingerprint: String,
}

/// `amai-hub pair --json` 的输出。
#[derive(Deserialize)]
struct Invitation {
    pairing_code: String,
    fingerprint: String,
    #[serde(default)]
    addresses: Vec<String>,
}

pub struct Connected {
    pub hub: HubClient,
    pub authenticator: Arc<DeviceKeyAuthenticator>,
}

impl Node {
    pub fn open(directory: PathBuf) -> Result<Self> {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(&directory)?;
        Ok(Self { directory })
    }

    fn keys(&self) -> DeviceKeyStore {
        // 一个目录只有一个身份，服务名与账户没有用。
        DeviceKeyStore::new(Arc::new(FileSecrets(self.directory.join("identity.json"))), "", "")
    }

    /// 应用用的布局：发件箱在这个目录下的 `outbox`。
    pub fn paths(&self) -> NodePaths {
        NodePaths::new(&self.directory, if cfg!(windows) { Os::Windows } else { Os::MacOs })
    }

    /// 已经写进发件箱的最后一批。
    pub fn progress(&self) -> Result<u64> {
        match fs::read_to_string(self.progress_file()) {
            Ok(text) => Ok(text.trim().parse()?),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(0),
            Err(error) => Err(error.into()),
        }
    }

    pub fn set_progress(&self, n: u64) -> Result<()> {
        Ok(write_whole(&self.progress_file(), n.to_string().as_bytes())?)
    }

    fn progress_file(&self) -> PathBuf {
        self.directory.join("progress")
    }

    /// 封装好的图像的（面，哈希）。先写它，再写发件箱：核对 Hub 收到的就是这台设备封装的。
    pub fn record_images(&self, images: &[(String, String)]) -> Result<()> {
        let mut ledger = fs::OpenOptions::new().create(true).append(true).open(self.directory.join("images.jsonl"))?;
        for (surface, sha256) in images {
            writeln!(ledger, "{}", json!({ "surface": surface, "sha256": sha256 }))?;
        }
        Ok(())
    }

    /// 读不出来而留在一边的发件箱有几个。
    pub fn unreadable_outboxes(&self) -> Result<usize> {
        let mut count = 0;
        for entry in fs::read_dir(&self.directory)? {
            count += usize::from(entry?.file_name().to_string_lossy().starts_with("outbox.unreadable-"));
        }
        Ok(count)
    }

    /// 已经配对过的 Hub。
    pub fn connect(&self, timeout: Duration) -> Result<Connected> {
        let saved = fs::read(self.directory.join("connection.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Connection>(&bytes).ok())
            .ok_or_else(|| ProbeError::new("this instance has no hub yet; run `pair` first"))?;
        self.client(&saved, Enrollment::None, "probe", timeout)
    }

    fn client(&self, to: &Connection, enrollment: Enrollment, name: &str, timeout: Duration) -> Result<Connected> {
        let address = RemoteHubAddress::parse(&to.address, &to.fingerprint)?;
        let device = DeviceDescription { name: name.to_owned(), platform: PLATFORM };
        let authenticator =
            Arc::new(DeviceKeyAuthenticator::new(self.keys(), enrollment, device, Arc::new(SystemClock)));
        let hub = HubClient::new(HubEndpoint::Remote(address), authenticator.clone()).with_timeout(timeout);
        Ok(Connected { hub, authenticator })
    }

    /// 用一次性配对码登记这台"设备"。`invitation` 是 `amai-hub pair --json` 的输出。
    pub async fn pair(&self, invitation: &[u8], address: Option<&str>, name: &str, timeout: Duration) -> Result<Value> {
        if self.keys().load().await?.is_some() {
            return Err(ProbeError::new("this instance is already paired").into());
        }
        let invitation: Invitation = serde_json::from_slice(invitation)
            .map_err(|_| ProbeError::new("standard input is not the output of `amai-hub pair --json`"))?;
        let address = address.or(invitation.addresses.first().map(String::as_str)).ok_or_else(|| {
            ProbeError::new("the hub does not listen for other devices (no address in the pairing information)")
        })?;
        let connection = Connection { address: address.to_owned(), fingerprint: invitation.fingerprint };
        let code = Enrollment::Code(PairingCode::new(invitation.pairing_code));
        let Connected { hub, authenticator } = self.client(&connection, code, name, timeout)?;

        // 证书不符时在这里就失败，配对码还没有发出去。
        let request = HelloRequest {
            protocol_version: PROTOCOL_VERSION,
            min_host_protocol_version: MIN_HUB_PROTOCOL_VERSION,
            client_name: "amai-node-probe".into(),
            platform: PLATFORM.into(),
            ..Default::default()
        };
        let hello = hub.service(SessionServiceClient::new).hello(request).await.map_err(HubError::from)?.into_owned();
        let now = SystemClock.now();
        authenticator.token(&hub, None).await?;
        write_whole(&self.directory.join("connection.json"), &serde_json::to_vec(&connection)?)?;
        let hub_time = hello.host_time.as_option();
        let offset = hub_time.and_then(|time| Timestamp::new(time.seconds, time.nanos).ok()).map(|time| time - now);
        Ok(json!({
            "device_id": authenticator.device_id().await?,
            "protocol_version": hello.protocol_version,
            "hub_version": hello.host_version,
            "clock_offset_seconds": offset.map(|span| (span.total(jiff::Unit::Millisecond).unwrap_or(0.0)).round() / 1000.0),
        }))
    }
}

pub const PLATFORM: &str = if cfg!(windows) { "windows" } else { "macos" };

/// 身份放在文件里而不是系统的凭据存储：测试实例不碰用户的钥匙串。
pub struct FileSecrets(pub PathBuf);

impl SecretStore for FileSecrets {
    fn get(&self, _: &str, _: &str) -> std::result::Result<Option<Vec<u8>>, SecretStoreError> {
        match fs::read(&self.0) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(SecretStoreError(error.kind().to_string())),
        }
    }

    fn set(&self, _: &str, _: &str, value: &[u8]) -> std::result::Result<(), SecretStoreError> {
        write_whole(&self.0, value).map_err(|error| SecretStoreError(error.kind().to_string()))
    }

    fn delete(&self, _: &str, _: &str) -> std::result::Result<(), SecretStoreError> {
        match fs::remove_file(&self.0) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(SecretStoreError(error.kind().to_string())),
            _ => Ok(()),
        }
    }
}

/// 整个替换一个文件。新文件从创建起就只有本人可读：私钥不会有一刻是别人可读的。
fn write_whole(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let temporary = path.with_extension("tmp");
    let mut options = fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut file = options.open(&temporary)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(&temporary, path)
}
