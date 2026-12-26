//! 这台设备配对过的远程 Hub（只记一个，最近配对的）。
//!
//! 地址与标识在设备的偏好里，私钥在系统的凭据存储里、按证书指纹存放。换 Hub 时两边的数据都留在原处。

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use super::endpoint::{HostPort, HubEndpoint, RemoteHubAddress, seen_address};

/// 设备的偏好。
pub trait PreferenceStore: Send + Sync {
    fn string(&self, key: &str) -> Option<String>;
    /// `None` 删除这一项。
    fn set_string(&self, key: &str, value: Option<&str>);
}

/// 偏好里的键。换成这个版本的应用时直接接着用，不能改名。
mod keys {
    /// 用哪个 Hub：`remote` 或没有（这台设备自己的）。
    pub const LAUNCH: &str = "hostLaunch";
    pub const ADDRESS: &str = "hostRemoteAddress";
    pub const FINGERPRINT: &str = "hostRemoteFingerprint";
    pub const DEVICE: &str = "hostRemoteDevice";
    pub const NAME: &str = "hostRemoteName";
}

const LAUNCH_REMOTE: &str = "remote";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RemoteHub {
    pub address: RemoteHubAddress,
    /// 这台设备在它上面的标识。
    pub device_id: String,
    /// 配对时它自报的名称，只用来显示。
    pub name: String,
}

impl RemoteHub {
    pub fn endpoint(&self) -> HubEndpoint {
        HubEndpoint::Remote(self.address.clone())
    }

    /// 它在这台设备上的目录（发件箱、外部 Agent 的令牌）。
    pub fn directory(&self, data_root: &Path) -> PathBuf {
        data_root.join("remote-hubs").join(self.address.fingerprint.key())
    }
}

/// 连接哪个 Hub 的设置。
#[derive(Clone)]
pub struct RemoteHubSettings(Arc<dyn PreferenceStore>);

/// 换地址失败。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum ChangeAddressError {
    #[error("not a hub address")]
    InvalidAddress,
    #[error("cannot reach the address")]
    Unreachable,
    /// 这个地址上的是另一个 Hub。
    #[error("another hub is at this address")]
    DifferentHub,
    #[error("no remote hub")]
    NoRemoteHub,
}

impl RemoteHubSettings {
    pub fn new(preferences: Arc<dyn PreferenceStore>) -> Self {
        Self(preferences)
    }

    /// 配对过的 Hub，不管现在是否在用。
    pub fn known(&self) -> Option<RemoteHub> {
        let text = |key| self.0.string(key).filter(|value| !value.is_empty());
        let address = RemoteHubAddress::parse(&text(keys::ADDRESS)?, &text(keys::FINGERPRINT)?).ok()?;
        let device_id = text(keys::DEVICE)?;
        let name = text(keys::NAME).unwrap_or_else(|| address.address.host().to_owned());
        Some(RemoteHub { address, device_id, name })
    }

    /// 在用的远程 Hub；`None` 表示用这台设备自己的。
    pub fn in_use(&self) -> Option<RemoteHub> {
        if self.0.string(keys::LAUNCH).as_deref() == Some(LAUNCH_REMOTE) { self.known() } else { None }
    }

    /// 下次启动时用远程的还是这台设备自己的。
    pub fn set_in_use(&self, remote: bool) {
        self.0.set_string(keys::LAUNCH, remote.then_some(LAUNCH_REMOTE));
    }

    pub fn save(&self, hub: &RemoteHub) {
        self.0.set_string(keys::ADDRESS, Some(&hub.address.address.to_string()));
        self.0.set_string(keys::FINGERPRINT, Some(&hub.address.fingerprint.to_string()));
        self.0.set_string(keys::DEVICE, Some(&hub.device_id));
        self.0.set_string(keys::NAME, Some(&hub.name));
    }

    /// 在用的 Hub 换了地址（路由器重新分配了 IP）。证书相同就是同一个 Hub，不用重新配对。下次启动时生效。
    pub async fn change_address(&self, typed: &str) -> Result<RemoteHub, ChangeAddressError> {
        let mut hub = self.in_use().ok_or(ChangeAddressError::NoRemoteHub)?;
        let address = HostPort::from_typed(typed).map_err(|_| ChangeAddressError::InvalidAddress)?;
        let seen = seen_address(address, Duration::from_secs(10)).await.map_err(|_| ChangeAddressError::Unreachable)?;
        if seen.fingerprint != hub.address.fingerprint {
            return Err(ChangeAddressError::DifferentHub);
        }
        hub.address = seen;
        self.save(&hub);
        Ok(hub)
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::sync::Mutex;

    use super::*;

    #[derive(Default)]
    struct MemoryPreferences(Mutex<HashMap<String, String>>);

    impl PreferenceStore for MemoryPreferences {
        fn string(&self, key: &str) -> Option<String> {
            self.0.lock().unwrap().get(key).cloned()
        }

        fn set_string(&self, key: &str, value: Option<&str>) {
            let mut values = self.0.lock().unwrap();
            match value {
                Some(value) => values.insert(key.into(), value.into()),
                None => values.remove(key),
            };
        }
    }

    fn hub() -> RemoteHub {
        RemoteHub {
            address: RemoteHubAddress::parse("[fd00::2]:47800", &"0a".repeat(32)).unwrap(),
            device_id: "dev-1".into(),
            name: "Studio".into(),
        }
    }

    #[test]
    fn a_paired_hub_is_remembered_whether_or_not_it_is_in_use() {
        let preferences = Arc::new(MemoryPreferences::default());
        let settings = RemoteHubSettings::new(preferences.clone());
        assert_eq!((settings.known(), settings.in_use()), (None, None));
        settings.save(&hub());
        settings.set_in_use(true);
        assert_eq!(settings.in_use(), Some(hub()));
        settings.set_in_use(false);
        assert_eq!((settings.known(), settings.in_use()), (Some(hub()), None));
        assert_eq!(preferences.string("hostLaunch"), None);
        assert_eq!(preferences.string("hostRemoteAddress").as_deref(), Some("[fd00::2]:47800"));
        assert_eq!(hub().directory(Path::new("/data")), Path::new("/data/remote-hubs/0a0a0a0a0a0a0a0a"));
    }

    #[test]
    fn an_incomplete_or_damaged_entry_is_not_a_hub_and_the_name_falls_back_to_the_host() {
        let preferences = Arc::new(MemoryPreferences::default());
        let settings = RemoteHubSettings::new(preferences.clone());
        settings.save(&hub());
        preferences.set_string("hostRemoteName", None);
        assert_eq!(settings.known().unwrap().name, "fd00::2");
        for (key, bad) in [("hostRemoteDevice", ""), ("hostRemoteFingerprint", "abc"), ("hostRemoteAddress", "host")] {
            settings.save(&hub());
            preferences.set_string(key, Some(bad));
            assert_eq!(settings.known(), None, "{key}");
        }
    }

    #[tokio::test]
    async fn the_address_changes_only_for_the_hub_in_use() {
        let settings = RemoteHubSettings::new(Arc::new(MemoryPreferences::default()));
        settings.save(&hub());
        assert_eq!(settings.change_address("192.168.1.5").await, Err(ChangeAddressError::NoRemoteHub));
        settings.set_in_use(true);
        assert_eq!(settings.change_address("http://x").await, Err(ChangeAddressError::InvalidAddress));
        assert_eq!(settings.change_address("127.0.0.1:1").await, Err(ChangeAddressError::Unreachable));
        assert_eq!(settings.in_use(), Some(hub()));
    }
}
