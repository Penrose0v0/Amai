//! 用哪一个 Hub：这台设备自己的（由应用启动与监管）、别人启动的，还是另一台设备上的。
//!
//! 环境变量优先于这台设备的偏好；两边的名字都已经在用，不能改。应用与外部 MCP 的转发程序用同一套推导。

use std::path::PathBuf;
use std::sync::Arc;

use super::remote::{RemoteHub, RemoteHubSettings};
use crate::instance::{BaseDirectories, Environment, HubLayout, Instance, LocalEndpoint, NodePaths};
use crate::preferences::{PreferenceStore, keys};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HubLocation {
    /// 这台设备自己的，由应用启动与监管。
    Managed(HubLayout),
    /// 在这台设备上，由别人启动（开发、测试、独立部署）：只连接。
    External { endpoint: LocalEndpoint, data_directory: PathBuf },
    /// 另一台设备上的，已经配对。这台设备自己的 Hub 不启动，数据留在原处。
    Remote(RemoteHub),
}

/// 推导位置所需的一切。
pub struct LocationInputs<'a> {
    pub preferences: Arc<dyn PreferenceStore>,
    pub environment: Environment<'a>,
    pub instance: &'a Instance,
    pub base: &'a BaseDirectories,
    pub paths: &'a NodePaths,
    /// 当前用户的编号，只在 macOS 上有意义。
    pub uid: u32,
}

impl LocationInputs<'_> {
    /// 一项设置：先看环境变量，再看偏好。空的等于没有。
    fn setting(&self, variable: &str, key: &str) -> Option<String> {
        // 外部 MCP 客户端的配置里可能还写着改名之前的变量名（`AMAI_HOST_`）。
        let from_environment = ["AMAI_HUB_", "AMAI_HOST_"].iter().find_map(|prefix| {
            let value = (self.environment)(&format!("{prefix}{variable}"));
            value.filter(|value| !value.is_empty())
        });
        from_environment.or_else(|| self.preferences.text(key).filter(|value| !value.is_empty()))
    }
}

/// 用本机的引导令牌、不登记设备身份地连接这台设备上的 Hub：只在开发与排查时指定。
pub fn uses_local_token(inputs: &LocationInputs) -> bool {
    inputs.setting("AUTH", keys::HUB_AUTH).as_deref() == Some("local")
}

impl HubLocation {
    pub fn find(inputs: &LocationInputs) -> Self {
        let data_directory = inputs.setting("DATA_DIR", keys::HUB_DATA_DIRECTORY);
        let endpoint = inputs.setting("SOCKET", keys::HUB_SOCKET);
        // 指明了位置，说的就是一个已经在运行的 Hub。
        let is_explicit = data_directory.is_some() || endpoint.is_some();
        let is_managed = match inputs.setting("LAUNCH", keys::HUB_LAUNCH).as_deref() {
            Some("managed") => true,
            Some("external") => false,
            Some("remote") => match RemoteHubSettings::new(inputs.preferences.clone()).known() {
                Some(remote) => return Self::Remote(remote),
                // 配对信息不完整：按没有选过处理。
                None => !is_explicit,
            },
            _ => !is_explicit,
        };
        if is_managed {
            return Self::Managed(HubLayout::new(inputs.paths, inputs.instance, inputs.uid));
        }
        let data_directory = match data_directory {
            Some(explicit) => inputs.base.expand(&explicit),
            None => inputs.base.app_data.join(inputs.instance.external_hub_directory_name()),
        };
        let endpoint = match endpoint {
            Some(explicit) => LocalEndpoint::parse(&explicit, inputs.base),
            None => LocalEndpoint::in_directory(&data_directory, inputs.paths.os()),
        };
        Self::External { endpoint, data_directory }
    }

    pub fn is_remote(&self) -> bool {
        matches!(self, Self::Remote(_))
    }

    /// Hub 的数据目录，引导令牌与外部 Agent 的令牌在里面。远程的 Hub 是它在这台设备上的目录。
    pub fn data_directory(&self, paths: &NodePaths) -> PathBuf {
        match self {
            Self::Managed(layout) => layout.data_directory.clone(),
            Self::External { data_directory, .. } => data_directory.clone(),
            Self::Remote(remote) => remote.directory(paths),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;
    use crate::hub::endpoint::RemoteHubAddress;
    use crate::instance::Os;
    use crate::preferences::{MemoryPreferences, Preference};

    fn find(environment: &[(&str, &str)], preferences: &[(&str, &str)]) -> HubLocation {
        let store = MemoryPreferences::default();
        for (key, value) in preferences {
            store.set(key, Preference::Text((*value).to_owned())).unwrap();
        }
        let environment: HashMap<&str, &str> = environment.iter().copied().collect();
        let base = BaseDirectories { app_data: "/home/data".into(), home: "/home".into() };
        HubLocation::find(&LocationInputs {
            preferences: Arc::new(store),
            environment: &|name| environment.get(name).map(|value| (*value).to_owned()),
            instance: &Instance::official(),
            base: &base,
            paths: &NodePaths::new("/home/data/Amai", Os::MacOs),
            uid: 501,
        })
    }

    fn external(socket: &str, data_directory: &str) -> HubLocation {
        HubLocation::External { endpoint: LocalEndpoint::Socket(socket.into()), data_directory: data_directory.into() }
    }

    #[test]
    fn the_application_runs_its_own_hub_unless_told_otherwise() {
        let paths = NodePaths::new("/home/data/Amai", Os::MacOs);
        let managed = HubLocation::Managed(HubLayout::new(&paths, &Instance::official(), 501));
        assert_eq!(managed.data_directory(&paths), PathBuf::from("/home/data/Amai/store"));
        assert_eq!(find(&[], &[]), managed);
        assert_eq!(find(&[("AMAI_HUB_SOCKET", "")], &[("hostLaunch", "")]), managed);
        assert_eq!(find(&[], &[("hostLaunch", "something-else")]), managed);
        // 明确要自己启动时，不理会别的位置。
        assert_eq!(find(&[("AMAI_HUB_LAUNCH", "managed")], &[("hostSocket", "/tmp/hub.sock")]), managed);
    }

    #[test]
    fn an_explicit_place_means_a_hub_somebody_else_started() {
        assert_eq!(find(&[], &[("hostSocket", "/tmp/hub.sock")]), external("/tmp/hub.sock", "/home/data/Amai-Host"));
        assert_eq!(find(&[("AMAI_HUB_DATA_DIR", "~/hub")], &[]), external("/home/hub/host.sock", "/home/hub"));
        assert_eq!(
            find(&[("AMAI_HUB_LAUNCH", "external")], &[]),
            external("/home/data/Amai-Host/host.sock", "/home/data/Amai-Host")
        );
    }

    #[test]
    fn the_environment_wins_over_the_preferences_under_its_new_and_its_old_name() {
        let preferences = [("hostDataDirectory", "/preferred")];
        let find = |environment: &[(&str, &str)]| find(environment, &preferences);
        assert_eq!(find(&[]), external("/preferred/host.sock", "/preferred"));
        assert_eq!(find(&[("AMAI_HOST_DATA_DIR", "/old")]), external("/old/host.sock", "/old"));
        assert_eq!(
            find(&[("AMAI_HOST_DATA_DIR", "/old"), ("AMAI_HUB_DATA_DIR", "/new")]),
            external("/new/host.sock", "/new")
        );
    }

    #[test]
    fn a_remote_hub_is_used_only_while_the_pairing_is_complete() {
        let fingerprint = "0a".repeat(32);
        let mut preferences = vec![
            ("hostLaunch", "remote"),
            ("hostRemoteAddress", "studio.local:47800"),
            ("hostRemoteFingerprint", fingerprint.as_str()),
            ("hostRemoteDevice", "device-1"),
        ];
        let remote = find(&[], &preferences);
        let expected = RemoteHub {
            address: RemoteHubAddress::parse("studio.local:47800", &fingerprint).unwrap(),
            device_id: "device-1".into(),
            name: "studio.local".into(),
        };
        assert_eq!(remote, HubLocation::Remote(expected));
        assert!(remote.is_remote());
        let paths = NodePaths::new("/home/data/Amai", Os::MacOs);
        assert_eq!(
            remote.data_directory(&paths),
            PathBuf::from("/home/data/Amai/remote-hubs/0a0a0a0a0a0a0a0a")
        );

        preferences.pop();
        assert!(matches!(find(&[], &preferences), HubLocation::Managed(_)));
        preferences.push(("hostSocket", "/tmp/hub.sock"));
        assert_eq!(find(&[], &preferences), external("/tmp/hub.sock", "/home/data/Amai-Host"));
    }
}
