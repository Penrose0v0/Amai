//! 这台设备配对过的远程 Hub（只记一个，最近配对的）。
//!
//! 地址与标识在设备的偏好里，私钥在系统的凭据存储里、按证书指纹存放。换 Hub 时两边的数据都留在原处。

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use super::endpoint::{HostPort, HubEndpoint, RemoteHubAddress, seen_address};
use crate::instance::NodePaths;
use crate::preferences::{Preference, PreferenceError, PreferenceStore, keys};

/// `keys::HUB_LAUNCH` 取这个值时用远程的 Hub；没有这一项时用这台设备自己的。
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
    pub fn directory(&self, paths: &NodePaths) -> PathBuf {
        paths.remote_hubs().join(self.address.fingerprint.key())
    }
}

/// 连接哪个 Hub 的设置。
#[derive(Clone)]
pub struct RemoteHubSettings(Arc<dyn PreferenceStore>);

/// 换地址失败。
#[derive(Debug, thiserror::Error)]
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
    #[error(transparent)]
    NotSaved(#[from] PreferenceError),
}

impl RemoteHubSettings {
    pub fn new(preferences: Arc<dyn PreferenceStore>) -> Self {
        Self(preferences)
    }

    /// 配对过的 Hub，不管现在是否在用。
    pub fn known(&self) -> Option<RemoteHub> {
        let text = |key| self.0.text(key).filter(|value| !value.is_empty());
        let address = RemoteHubAddress::parse(&text(keys::REMOTE_ADDRESS)?, &text(keys::REMOTE_FINGERPRINT)?).ok()?;
        let device_id = text(keys::REMOTE_DEVICE)?;
        let name = text(keys::REMOTE_NAME).unwrap_or_else(|| address.address.host().to_owned());
        Some(RemoteHub { address, device_id, name })
    }

    /// 在用的远程 Hub；`None` 表示用这台设备自己的。
    pub fn in_use(&self) -> Option<RemoteHub> {
        if self.0.text(keys::HUB_LAUNCH).as_deref() == Some(LAUNCH_REMOTE) { self.known() } else { None }
    }

    /// 下次启动时用远程的还是这台设备自己的。
    pub fn set_in_use(&self, remote: bool) -> Result<(), PreferenceError> {
        if remote {
            self.0.set(keys::HUB_LAUNCH, Preference::Text(LAUNCH_REMOTE.to_owned()))
        } else {
            self.0.remove(keys::HUB_LAUNCH)
        }
    }

    pub fn save(&self, hub: &RemoteHub) -> Result<(), PreferenceError> {
        let entries = [
            (keys::REMOTE_ADDRESS, hub.address.address.to_string()),
            (keys::REMOTE_FINGERPRINT, hub.address.fingerprint.to_string()),
            (keys::REMOTE_DEVICE, hub.device_id.clone()),
            (keys::REMOTE_NAME, hub.name.clone()),
        ];
        entries.into_iter().try_for_each(|(key, text)| self.0.set(key, Preference::Text(text)))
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
        self.save(&hub)?;
        Ok(hub)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::preferences::MemoryPreferences;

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
        settings.save(&hub()).unwrap();
        settings.set_in_use(true).unwrap();
        assert_eq!(settings.in_use(), Some(hub()));
        settings.set_in_use(false).unwrap();
        assert_eq!((settings.known(), settings.in_use()), (Some(hub()), None));
        assert_eq!(preferences.text("hostLaunch"), None);
        assert_eq!(preferences.text("hostRemoteAddress").as_deref(), Some("[fd00::2]:47800"));
        let paths = NodePaths::new("/data", crate::instance::Os::MacOs);
        assert_eq!(hub().directory(&paths), std::path::Path::new("/data/remote-hubs/0a0a0a0a0a0a0a0a"));
    }

    #[test]
    fn an_incomplete_or_damaged_entry_is_not_a_hub_and_the_name_falls_back_to_the_host() {
        let preferences = Arc::new(MemoryPreferences::default());
        let settings = RemoteHubSettings::new(preferences.clone());
        settings.save(&hub()).unwrap();
        preferences.remove("hostRemoteName").unwrap();
        assert_eq!(settings.known().unwrap().name, "fd00::2");
        for (key, bad) in [("hostRemoteDevice", ""), ("hostRemoteFingerprint", "abc"), ("hostRemoteAddress", "host")] {
            settings.save(&hub()).unwrap();
            preferences.set(key, Preference::Text(bad.into())).unwrap();
            assert_eq!(settings.known(), None, "{key}");
        }
    }

    #[tokio::test]
    async fn the_address_changes_only_for_the_hub_in_use() {
        let settings = RemoteHubSettings::new(Arc::new(MemoryPreferences::default()));
        settings.save(&hub()).unwrap();
        let change = async |typed| settings.change_address(typed).await.unwrap_err();
        assert!(matches!(change("192.168.1.5").await, ChangeAddressError::NoRemoteHub));
        settings.set_in_use(true).unwrap();
        assert!(matches!(change("http://x").await, ChangeAddressError::InvalidAddress));
        assert!(matches!(change("127.0.0.1:1").await, ChangeAddressError::Unreachable));
        assert_eq!(settings.in_use(), Some(hub()));
    }
}
