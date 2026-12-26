//! 接管之后，把这台设备的凭据（API Key、ChatGPT 的登录）交给 Hub。
//!
//! 由应用读自己存的条目再交过去：条目的访问控制认的是应用，Hub 去读会弹出系统的授权框。Hub 只填空，已经有的一项不覆盖。
//! 每次接管只做一次，记在偏好里：之后用户在 Hub 上删掉的 Key 不会又被导入。这台设备上的条目不删，回到旧版本时还能用。

use std::path::PathBuf;
use std::sync::Arc;

use http::Method;
use serde::{Deserialize, Serialize};
use serde_json::json;

use super::{Step, SyncError};
use crate::hub::admin::{self, HubAdmin};
use crate::hub::errors::HubError;
use crate::platform::SecretStore;
use crate::preferences::{Preference, PreferenceStore, keys};

const PATH: &str = "/v1/admin/secrets/import";

/// 条目的名称（服务名在前缀后面的部分，也是 Hub 那边的名称）与账户名。
const ITEMS: [(&str, &str); 4] = [
    ("anthropic", "api-key"),
    ("openai", "api-key"),
    ("chatgpt.credential", "credential"),
    ("chatgpt.host-id", "credential"),
];

pub struct SecretsImport {
    pub hub: Arc<dyn HubAdmin>,
    pub secrets: Arc<dyn SecretStore>,
    pub preferences: Arc<dyn PreferenceStore>,
    /// [`Instance::secret_service_prefix`](crate::instance::Instance::secret_service_prefix)。
    pub service_prefix: String,
    /// 接管日志在这里。
    pub hub_data_directory: PathBuf,
}

#[derive(Serialize)]
struct Item {
    name: &'static str,
    value: String,
}

impl SecretsImport {
    pub const STEP: &str = "keychain-import";

    pub fn step(self) -> Step {
        let import = Arc::new(self);
        Step::new(Self::STEP, move || {
            let import = import.clone();
            async move { import.run().await }
        })
    }

    async fn run(&self) -> Result<(), SyncError> {
        let Some(adoption) = self.adoption().await else { return Ok(()) };
        if self.preferences.text(keys::SECRETS_IMPORTED_FOR).as_deref() == Some(adoption.as_str()) {
            return Ok(());
        }
        let (items, complete) = self.items().await;
        if !items.is_empty() {
            match self.hub.admin(Method::POST, PATH.to_owned(), Some(json!({ "items": items }))).await {
                Ok(reply) => {
                    #[derive(Deserialize)]
                    struct Reply {
                        imported: Vec<String>,
                    }
                    let imported = admin::decode::<Reply>(&reply)?.imported.len();
                    tracing::info!(target: "hub.sync", imported, found = items.len(), "credentials handed over to the hub");
                }
                Err(error) if refused(&error) => {
                    tracing::error!(target: "hub.sync", %error, "the hub did not take the credentials");
                    return Ok(());
                }
                Err(error) => return Err(error.into()),
            }
        }
        if complete {
            self.preferences.set(keys::SECRETS_IMPORTED_FOR, Preference::Text(adoption))?;
        }
        Ok(())
    }

    /// 已经提交的接管，用提交的时刻区分：退回旧版本再接管一次时要重新导入。
    async fn adoption(&self) -> Option<String> {
        #[derive(Deserialize)]
        struct Journal {
            state: String,
            committed_at: Option<String>,
            started_at: Option<String>,
        }
        let journal = tokio::fs::read(self.hub_data_directory.join("host-adoption.json")).await.ok()?;
        let journal: Journal = serde_json::from_slice(&journal).ok()?;
        (journal.state == "committed")
            .then(|| journal.committed_at.or(journal.started_at).unwrap_or_else(|| "committed".to_owned()))
    }

    /// 存着的凭据，以及是不是每一项都读到了结论。
    ///
    /// 系统不让读（用户拒绝了授权框、凭据存储锁着）不当作失败：重试会一遍遍弹出授权框。不记成做完，下次就绪再试。
    async fn items(&self) -> (Vec<Item>, bool) {
        let (secrets, prefix) = (self.secrets.clone(), self.service_prefix.clone());
        let read = tokio::task::spawn_blocking(move || {
            let mut complete = true;
            let mut items = Vec::new();
            for (name, account) in ITEMS {
                match secrets.get(&format!("{prefix}.{name}"), account) {
                    Ok(value) => {
                        let value = value.and_then(|value| String::from_utf8(value).ok()).unwrap_or_default();
                        if !value.is_empty() {
                            items.push(Item { name, value });
                        }
                    }
                    Err(error) => {
                        tracing::warn!(target: "hub.sync", item = name, %error, "a credential could not be read");
                        complete = false;
                    }
                }
            }
            (items, complete)
        });
        read.await.unwrap_or_default()
    }
}

/// Hub 明确不收：再试也一样，等下一次就绪。暂时忙不过来的不算。
fn refused(error: &HubError) -> bool {
    let HubError::Call(call) = error else { return false };
    call.http_status.is_some_and(|status| (400..500).contains(&status) && !matches!(status, 408 | 429))
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::sync::Mutex;

    use super::*;
    use crate::hub::admin::testing::ScriptedAdmin;
    use crate::platform::SecretStoreError;
    use crate::preferences::MemoryPreferences;

    /// 名称是完整的服务名。`locked` 里的读不出来。
    #[derive(Default)]
    struct Secrets {
        items: HashMap<String, Vec<u8>>,
        locked: Mutex<Vec<String>>,
    }

    impl SecretStore for Secrets {
        fn get(&self, service: &str, account: &str) -> Result<Option<Vec<u8>>, SecretStoreError> {
            let key = format!("{service}/{account}");
            if self.locked.lock().unwrap().contains(&key) {
                return Err(SecretStoreError("denied".into()));
            }
            Ok(self.items.get(&key).cloned())
        }

        fn set(&self, _: &str, _: &str, _: &[u8]) -> Result<(), SecretStoreError> {
            unreachable!("the import never writes")
        }

        fn delete(&self, _: &str, _: &str) -> Result<(), SecretStoreError> {
            unreachable!("the import never deletes")
        }
    }

    struct Fixture {
        import: SecretsImport,
        hub: Arc<ScriptedAdmin>,
        secrets: Arc<Secrets>,
        preferences: Arc<MemoryPreferences>,
        directory: tempfile::TempDir,
    }

    fn fixture(items: &[(&str, &[u8])], replies: &[(u16, &str)]) -> Fixture {
        let directory = tempfile::tempdir().unwrap();
        let hub = Arc::new(ScriptedAdmin::new(replies));
        let items = items.iter().map(|(key, value)| (format!("com.amai.test.{key}"), value.to_vec())).collect();
        let secrets = Arc::new(Secrets { items, ..Default::default() });
        let preferences = Arc::new(MemoryPreferences::default());
        let import = SecretsImport {
            hub: hub.clone(),
            secrets: secrets.clone(),
            preferences: preferences.clone(),
            service_prefix: "com.amai.test".into(),
            hub_data_directory: directory.path().into(),
        };
        Fixture { import, hub, secrets, preferences, directory }
    }

    impl Fixture {
        fn adopted(&self, journal: &str) {
            std::fs::write(self.directory.path().join("host-adoption.json"), journal).unwrap();
        }

        fn marker(&self) -> Option<String> {
            self.preferences.text(keys::SECRETS_IMPORTED_FOR)
        }
    }

    const COMMITTED: &str = r#"{"state":"committed","started_at":"T1","committed_at":"T2"}"#;

    #[tokio::test]
    async fn each_adoption_imports_the_credentials_once() {
        let items: [(&str, &[u8]); 5] = [
            ("anthropic/api-key", b"synthetic-a"),
            ("chatgpt.credential/credential", b"{}"),
            ("chatgpt.host-id/credential", b""),
            ("openai/api-key", b"\xff\xfe"),
            ("other/api-key", b"not ours"),
        ];
        let f = fixture(&items, &[(200, r#"{"imported":["anthropic"],"skipped":["chatgpt.credential"]}"#); 2]);
        f.import.run().await.unwrap();
        f.adopted(r#"{"state":"in_progress","started_at":"T1"}"#);
        f.import.run().await.unwrap();
        assert!(f.hub.calls().is_empty() && f.marker().is_none(), "nothing was adopted yet");

        f.adopted(COMMITTED);
        f.import.run().await.unwrap();
        f.import.run().await.unwrap();
        let expected = json!({"items": [
            {"name": "anthropic", "value": "synthetic-a"},
            {"name": "chatgpt.credential", "value": "{}"},
        ]});
        assert_eq!(f.hub.calls(), [(format!("POST {PATH}"), Some(expected))]);
        assert_eq!(f.marker().as_deref(), Some("T2"));

        // 退回旧版本之后又接管了一次。
        f.adopted(r#"{"state":"committed","started_at":"T3"}"#);
        f.import.run().await.unwrap();
        assert_eq!((f.hub.calls().len(), f.marker().as_deref()), (2, Some("T3")));
    }

    #[tokio::test]
    async fn without_credentials_there_is_nothing_to_ask_the_hub() {
        let f = fixture(&[], &[]);
        f.adopted(COMMITTED);
        f.import.run().await.unwrap();
        assert_eq!((f.hub.calls().len(), f.marker().as_deref()), (0, Some("T2")));
    }

    #[tokio::test]
    async fn a_refusal_waits_for_the_next_start_and_a_busy_hub_is_asked_again() {
        let items: [(&str, &[u8]); 1] = [("openai/api-key", b"synthetic")];
        let f = fixture(
            &items,
            &[(400, r#"{"error":"invalid_argument"}"#), (500, ""), (429, ""), (200, r#"{"imported":[]}"#)],
        );
        f.adopted(COMMITTED);
        assert_eq!(f.import.run().await, Ok(()), "asking again would not help");
        assert_eq!(f.marker(), None);
        assert!(f.import.run().await.is_err() && f.import.run().await.is_err());
        assert_eq!(f.marker(), None);
        f.import.run().await.unwrap();
        assert_eq!(f.marker().as_deref(), Some("T2"));
    }

    /// 读不到不等于没有：读得到的先交出去，读不到的留给下一次，不一遍遍地问用户。
    #[tokio::test]
    async fn an_unreadable_credential_is_left_for_the_next_start() {
        let items: [(&str, &[u8]); 2] = [("anthropic/api-key", b"one"), ("openai/api-key", b"two")];
        let f = fixture(&items, &[(200, r#"{"imported":["anthropic"]}"#), (200, r#"{"imported":["openai"]}"#)]);
        f.adopted(COMMITTED);
        f.secrets.locked.lock().unwrap().push("com.amai.test.openai/api-key".into());
        f.import.run().await.unwrap();
        assert_eq!((f.hub.calls().len(), f.marker()), (1, None));
        f.secrets.locked.lock().unwrap().clear();
        f.import.run().await.unwrap();
        assert_eq!((f.hub.calls().len(), f.marker().as_deref()), (2, Some("T2")));
    }
}
