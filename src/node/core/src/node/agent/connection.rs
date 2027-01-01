//! 用哪一个 Agent，记在这台设备的偏好里。令牌不在这里：本机的由 Agent 自己保管，远程的在系统的凭据存储里。

use serde::{Deserialize, Serialize};

use crate::hub::endpoint::{InvalidAddress, RemoteHubAddress};
use crate::preferences::{Preference, PreferenceError, PreferenceStore, keys};

/// 偏好里的写法与 macOS 上已经安装的版本相同，两边都读得到对方写的：字段名不能改，`machine` 与 `isEnabled` 总要写出来。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Connection {
    /// 没有：装在这台设备上的。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<Remote>,
    /// 那台机器自己报的名称。
    pub machine: String,
    pub is_enabled: bool,
    /// 由这里告诉它怎样连到 Amai 的：MCP 地址，或 `amai-mcp`。没有：还没有告诉过。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hub: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Remote {
    /// `主机:端口`。
    pub address: String,
    /// 配对时确认过的证书，十六进制。它也是令牌在凭据存储里的账户名。
    pub fingerprint: String,
    /// Agent 给这台设备的编号。
    pub client: String,
}

impl Remote {
    pub fn address(&self) -> Result<RemoteHubAddress, InvalidAddress> {
        RemoteHubAddress::parse(&self.address, &self.fingerprint)
    }
}

impl Connection {
    pub fn local() -> Self {
        Self { remote: None, machine: String::new(), is_enabled: true, hub: None }
    }

    pub fn load(store: &dyn PreferenceStore) -> Option<Self> {
        let data = store.data(keys::AGENT)?;
        let connection = serde_json::from_slice(&data);
        connection.inspect_err(|_| tracing::error!("the saved agent connection could not be read")).ok()
    }

    pub fn save(connection: Option<&Self>, store: &dyn PreferenceStore) -> Result<(), PreferenceError> {
        match connection {
            Some(connection) => {
                let data = serde_json::to_vec(connection).map_err(std::io::Error::from)?;
                store.set(keys::AGENT, Preference::Data(data))
            }
            None => store.remove(keys::AGENT),
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;
    use crate::preferences::MemoryPreferences;

    const FINGERPRINT: &str = "0a0b0c0d0e0f0a0b0a0b0c0d0e0f0a0b0a0b0c0d0e0f0a0b0a0b0c0d0e0f0a0b";

    fn remote() -> Connection {
        Connection {
            remote: Some(Remote {
                address: "192.0.2.9:7718".into(),
                fingerprint: FINGERPRINT.into(),
                client: "c1".into(),
            }),
            machine: "Studio".into(),
            is_enabled: false,
            hub: Some("https://192.0.2.7:47800/mcp".into()),
        }
    }

    /// Swift 的 `JSONEncoder` 写出的样子：没有值的字段不写，斜杠转义，字段的先后不定。
    #[test]
    fn the_connection_saved_by_the_installed_version_is_taken_over() {
        let store = MemoryPreferences::default();
        let save = |text: &str| store.set("amai.agent", Preference::Data(text.into())).unwrap();
        save(r#"{"machine":"","isEnabled":true}"#);
        assert_eq!(Connection::load(&store), Some(Connection::local()));
        save(&format!(
            r#"{{"hub":"https:\/\/192.0.2.7:47800\/mcp","isEnabled":false,"remote":{{"fingerprint":"{FINGERPRINT}","client":"c1","address":"192.0.2.9:7718"}},"machine":"Studio"}}"#
        ));
        assert_eq!(Connection::load(&store), Some(remote()));
        assert_eq!(remote().remote.unwrap().address().unwrap().fingerprint.to_string(), FINGERPRINT);

        // 读不出来的不当作别的。
        save("{}");
        assert_eq!(Connection::load(&store), None);
        store.set("amai.agent", Preference::Text(r#"{"machine":"","isEnabled":true}"#.into())).unwrap();
        assert_eq!(Connection::load(&store), None);
    }

    /// 另一边要求 `machine` 与 `isEnabled` 总是在，没有值的字段不能写成 `null` 以外的东西。
    #[test]
    fn what_is_saved_is_what_the_installed_version_writes() {
        let store = MemoryPreferences::default();
        let saved = || serde_json::from_slice::<Value>(&store.data("amai.agent").unwrap()).unwrap();
        Connection::save(Some(&Connection::local()), &store).unwrap();
        assert_eq!(saved(), json!({ "machine": "", "isEnabled": true }));
        Connection::save(Some(&remote()), &store).unwrap();
        assert_eq!(
            saved(),
            json!({ "remote": { "address": "192.0.2.9:7718", "fingerprint": FINGERPRINT, "client": "c1" },
                    "machine": "Studio", "isEnabled": false, "hub": "https://192.0.2.7:47800/mcp" })
        );
        assert_eq!(Connection::load(&store), Some(remote()));
        Connection::save(None, &store).unwrap();
        assert_eq!(store.get("amai.agent"), None);
    }
}
