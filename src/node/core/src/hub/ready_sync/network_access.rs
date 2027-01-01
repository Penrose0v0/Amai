//! 这台设备上的 Hub 接不接受其他设备的连接。
//!
//! 开不开由这台设备的用户决定，存在它的偏好里。Hub 不记住：每次就绪之后告诉它一次，改了设置再告诉一次。
//! 只在 Hub 由这台设备上的应用启动时有意义。

use std::net::IpAddr;
use std::sync::Arc;
use std::time::Duration;

use amai_contract::node;
use connectrpc::ErrorCode;
use http::Method;
use serde::Deserialize;
use serde_json::json;
use tokio::sync::watch;

use super::{Step, SyncError};
use crate::hub::admin::{self, HubAdmin};
use crate::hub::endpoint::DEFAULT_PORT;
use crate::hub::errors::HubError;
use crate::preferences::{Preference, PreferenceError, PreferenceStore, keys};

/// 这台设备在网络上的地址与名称。
pub type LocalAddresses = Arc<dyn Fn() -> Vec<String> + Send + Sync>;

pub struct NetworkAccess {
    hub: Arc<dyn HubAdmin>,
    preferences: Arc<dyn PreferenceStore>,
    /// 用户没有另外指定端口时用它（[`Instance::hub_network_port`](crate::instance::Instance::hub_network_port)）。
    default_port: u16,
    local_addresses: LocalAddresses,
    state: watch::Sender<State>,
    listening: watch::Sender<bool>,
}

#[derive(Default)]
struct State {
    /// 设置每改一次加一：改之前发出的请求，晚到的结果不算数。
    revision: u64,
    /// 告诉 Hub 之后的结果。`None`：还没有告诉过，或者设置刚改过。
    outcome: Option<Result<Listening, node::NetworkAccessError>>,
}

/// Hub 对告诉它的设置的答复。
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct Listening {
    /// 正在监听的地址；空表示没有在监听。
    #[serde(rename = "listen")]
    pub address: String,
    /// 它出示的证书的指纹，与配对时给别的设备的是同一个。
    #[serde(default)]
    pub fingerprint: String,
}

struct Settings {
    enabled: bool,
    /// IPv6 不带方括号。空是所有网络。
    host: String,
    port: u16,
}

impl Settings {
    /// Hub 要监听的地址，空表示不监听。
    fn listen(&self) -> String {
        if self.enabled { host_port(&self.host, self.port) } else { String::new() }
    }

    /// 在新设备上可以输入的写法：缺省端口不写。
    fn reachable(&self, local: &LocalAddresses) -> Vec<String> {
        let hosts = if self.host.is_empty() { local() } else { vec![self.host.clone()] };
        if self.port == DEFAULT_PORT {
            return hosts;
        }
        hosts.iter().map(|host| host_port(host, self.port)).collect()
    }
}

fn host_port(host: &str, port: u16) -> String {
    if host.contains(':') { format!("[{host}]:{port}") } else { format!("{host}:{port}") }
}

impl NetworkAccess {
    pub const STEP: &str = "network-access";

    pub fn new(
        hub: Arc<dyn HubAdmin>,
        preferences: Arc<dyn PreferenceStore>,
        default_port: u16,
        local_addresses: LocalAddresses,
    ) -> Self {
        let (state, listening) = Default::default();
        Self { hub, preferences, default_port, local_addresses, state, listening }
    }

    pub fn step(self: &Arc<Self>) -> Step {
        let access = self.clone();
        Step::new(Self::STEP, move || {
            let access = access.clone();
            async move { access.apply().await }
        })
    }

    /// 改设置，没有给出的一项不动。重做 [`STEP`](Self::STEP) 之后生效，用 [`settled`](Self::settled) 等结果。
    pub fn set(&self, enabled: Option<bool>, host: Option<&str>) -> Result<(), PreferenceError> {
        if let Some(enabled) = enabled {
            self.preferences.set(keys::NETWORK_ENABLED, Preference::Boolean(enabled))?;
        }
        if let Some(host) = host {
            let host = host.trim().trim_start_matches('[').trim_end_matches(']');
            self.preferences.set(keys::NETWORK_HOST, Preference::Text(host.to_owned()))?;
        }
        self.state.send_modify(|state| *state = State { revision: state.revision + 1, outcome: None });
        Ok(())
    }

    /// 等改过的设置有了结果（不管成不成），最多等 `limit`：Hub 正在重新启动时，要过一会儿才会告诉它。
    pub async fn settled(&self, limit: Duration) -> node::NetworkAccess {
        let mut state = self.state.subscribe();
        let _ = tokio::time::timeout(limit, state.wait_for(|state| state.outcome.is_some())).await;
        self.current()
    }

    pub fn current(&self) -> node::NetworkAccess {
        let settings = self.settings();
        let (listening, error) = match self.state.borrow().outcome.clone() {
            None => Default::default(),
            Some(Ok(listening)) => (listening.address, Default::default()),
            Some(Err(error)) => (String::new(), error),
        };
        node::NetworkAccess {
            manages_hub: true,
            enabled: settings.enabled,
            reachable_addresses: settings.reachable(&self.local_addresses),
            host: settings.host,
            // 主机名不属于哪一个网络。
            networks: (self.local_addresses)().into_iter().filter(|host| host.parse::<IpAddr>().is_ok()).collect(),
            listening,
            error: error.into(),
            ..Default::default()
        }
    }

    /// 用户允许其他设备连接。
    pub fn is_enabled(&self) -> bool {
        self.settings().enabled
    }

    /// Hub 正在哪里接受其他设备的连接，出示哪张证书。没有在监听、还不知道时是 `None`。
    pub fn endpoint(&self) -> Option<Listening> {
        let listening = self.state.borrow().outcome.clone()?.ok()?;
        (!listening.address.is_empty()).then_some(listening)
    }

    /// Hub 正在接受其他设备的连接：只有这时才可能出现配对请求。
    pub fn listening(&self) -> watch::Receiver<bool> {
        self.listening.subscribe()
    }

    async fn apply(&self) -> Result<(), SyncError> {
        let revision = self.state.borrow().revision;
        let request = json!({ "listen": self.settings().listen() });
        let reply = self.hub.admin(Method::PUT, "/v1/admin/network".to_owned(), Some(request)).await;
        let result = reply.and_then(|reply| admin::decode::<Listening>(&reply));
        let listening = result.as_ref().is_ok_and(|reply| !reply.address.is_empty());
        self.state.send_if_modified(|state| {
            let current = state.revision == revision;
            if current {
                state.outcome = Some(result.clone().map_err(|error| category(&error)));
            }
            current
        });
        // 在这之后：等到开始监听的一方接着就会问 [`endpoint`](Self::endpoint)。
        self.listening.send_if_modified(|current| std::mem::replace(current, listening) != listening);
        result.map(drop).map_err(SyncError::from)
    }

    fn settings(&self) -> Settings {
        let port = self.preferences.number(keys::NETWORK_PORT).and_then(|port| u16::try_from(port).ok());
        Settings {
            enabled: self.preferences.flag(keys::NETWORK_ENABLED).unwrap_or(false),
            host: self.preferences.text(keys::NETWORK_HOST).unwrap_or_default(),
            port: port.filter(|port| *port != 0).unwrap_or(self.default_port),
        }
    }
}

fn category(error: &HubError) -> node::NetworkAccessError {
    match error.code() {
        // 网络没有连上、端口被占用，或者写下的不是一个地址。
        Some(ErrorCode::Aborted | ErrorCode::InvalidArgument) => node::NetworkAccessError::AddressUnavailable,
        _ => node::NetworkAccessError::HubUnreachable,
    }
}

#[cfg(test)]
mod tests {
    use bytes::Bytes;
    use futures::future::BoxFuture;
    use serde_json::Value;
    use tokio::sync::Semaphore;

    use super::*;
    use crate::hub::admin::testing::ScriptedAdmin;
    use crate::hub::ready_sync::ReadySync;
    use crate::preferences::MemoryPreferences;

    struct Fixture {
        access: Arc<NetworkAccess>,
        hub: Arc<ScriptedAdmin>,
        preferences: Arc<MemoryPreferences>,
    }

    fn fixture(port: u16, replies: &[(u16, &str)]) -> Fixture {
        let (hub, preferences) = (Arc::new(ScriptedAdmin::new(replies)), Arc::new(MemoryPreferences::default()));
        let local: LocalAddresses = Arc::new(|| vec!["192.0.2.7".into(), "fd00::7".into(), "desk.local".into()]);
        Fixture {
            access: Arc::new(NetworkAccess::new(hub.clone(), preferences.clone(), port, local)),
            hub,
            preferences,
        }
    }

    impl Fixture {
        fn requested(&self) -> Vec<Value> {
            self.hub
                .calls()
                .into_iter()
                .map(|(call, body)| {
                    assert_eq!(call, "PUT /v1/admin/network");
                    body.unwrap()["listen"].clone()
                })
                .collect()
        }
    }

    const OFF: (u16, &str) = (200, r#"{"listen":"","fingerprint":"f"}"#);
    const ON: (u16, &str) = (200, r#"{"listen":"[::]:47800","fingerprint":"f"}"#);
    const TAKEN: (u16, &str) = (409, r#"{"error":"address_unavailable"}"#);

    #[tokio::test]
    async fn the_hub_is_told_where_to_listen() {
        let f = fixture(47_800, &[OFF, ON, ON, ON, ON]);
        f.access.apply().await.unwrap();
        f.access.set(Some(true), None).unwrap();
        f.access.apply().await.unwrap();
        for host in ["192.0.2.9", " [fd00::9] "] {
            f.access.set(None, Some(host)).unwrap();
            f.access.apply().await.unwrap();
        }
        f.preferences.set(keys::NETWORK_PORT, Preference::Integer(50_000)).unwrap();
        f.access.apply().await.unwrap();
        assert_eq!(f.requested(), ["", ":47800", "192.0.2.9:47800", "[fd00::9]:47800", "[fd00::9]:50000"]);
    }

    #[test]
    fn new_devices_are_told_an_address_they_can_type() {
        let f = fixture(47_800, &[]);
        assert_eq!(f.access.current().reachable_addresses, ["192.0.2.7", "fd00::7", "desk.local"]);
        f.access.set(None, Some("192.0.2.9")).unwrap();
        assert_eq!(f.access.current().reachable_addresses, ["192.0.2.9"]);
        assert_eq!(f.access.current().networks, ["192.0.2.7", "fd00::7"], "to choose another one");
        let other_port = fixture(47_810, &[]);
        assert_eq!(
            other_port.access.current().reachable_addresses,
            ["192.0.2.7:47810", "[fd00::7]:47810", "desk.local:47810"]
        );
    }

    #[tokio::test(start_paused = true)]
    async fn a_changed_setting_is_applied_again_until_the_address_can_be_used() {
        let f = fixture(47_800, &[OFF, TAKEN, (400, r#"{"error":"invalid_address"}"#), (503, ""), ON]);
        let sync = ReadySync::new([f.access.step()]);
        let listening = f.access.listening();
        sync.hub_ready();
        let off = f.access.settled(Duration::from_secs(60)).await;
        assert_eq!((off.enabled, off.listening.as_str(), *listening.borrow()), (false, "", false));
        assert_eq!(f.access.endpoint(), None);

        f.access.set(Some(true), None).unwrap();
        sync.rerun(NetworkAccess::STEP);
        let taken = f.access.settled(Duration::from_secs(60)).await;
        assert!(taken.enabled && taken.listening.is_empty());
        assert_eq!(taken.error.as_known(), Some(node::NetworkAccessError::AddressUnavailable));

        // 之后的几次：地址不对、Hub 忙，最后成功。
        tokio::time::sleep(Duration::from_millis(1_500)).await;
        assert_eq!(f.access.current().error.as_known(), Some(node::NetworkAccessError::AddressUnavailable));
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(f.access.current().error.as_known(), Some(node::NetworkAccessError::HubUnreachable));
        assert!(!*listening.borrow());
        tokio::time::sleep(Duration::from_secs(4)).await;
        assert_eq!(f.access.current().listening, "[::]:47800");
        assert!(*listening.borrow());
        let expected = Listening { address: "[::]:47800".into(), fingerprint: "f".into() };
        assert_eq!(f.access.endpoint(), Some(expected));
    }

    /// 等放行才答复的 Hub。
    struct Gated(Arc<Semaphore>);

    impl HubAdmin for Gated {
        fn admin(&self, _: Method, _: String, _: Option<Value>) -> BoxFuture<'static, Result<Bytes, HubError>> {
            let gate = self.0.clone();
            Box::pin(async move {
                let _permit = gate.acquire().await.unwrap();
                Ok(Bytes::from_static(ON.1.as_bytes()))
            })
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_late_reply_about_the_previous_setting_is_not_shown() {
        let gate = Arc::new(Semaphore::new(0));
        let preferences = Arc::new(MemoryPreferences::default());
        let access = NetworkAccess::new(Arc::new(Gated(gate.clone())), preferences, 47_800, Arc::new(Vec::new));
        access.set(Some(true), None).unwrap();
        let applied = async {
            tokio::time::sleep(Duration::from_secs(1)).await;
            access.set(Some(false), None).unwrap();
            gate.add_permits(1);
        };
        let (result, ()) = tokio::join!(access.apply(), applied);
        result.unwrap();
        let shown = access.settled(Duration::from_secs(1)).await;
        assert_eq!((shown.enabled, shown.listening.as_str()), (false, ""));
    }
}
