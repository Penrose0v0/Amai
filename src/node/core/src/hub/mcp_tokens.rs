//! 对外 MCP 客户端的令牌（docs/host-client-architecture.md §8.7）。
//!
//! 外部 Agent 启动的转发程序（`amai-mcp --client <名称>`）从 `<Hub 数据目录>/mcp-tokens/<名称>.token` 读令牌，令牌决定主体
//! `external:mcp:<名称>`，能看到什么由授权表决定。用户给一个客户端授权时在这里签发，撤销它的最后一条授权时吊销。
//!
//! 授权与令牌都以 Hub 为准，几台设备上的应用都能管理。Hub 记下每个令牌签发给哪台设备，这里只补签、替换这台设备自己的：
//! 别的设备上的 Agent 在这里没有文件是正常的，不能因此吊销重签。用命令行签发、交给没有应用的机器的令牌（docs/mcp.md）
//! 记的是 Hub 所在的设备，同样没有文件。

use std::collections::BTreeSet;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use amai_contract::hub;
use connectrpc::ErrorCode;
use http::Method;
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};

use super::admin::{self, HubAdmin};
use super::client::HubClient;
use super::errors::{HubCallError, HubError};
use super::ready_sync::{Step, SyncError};
use crate::files;

const PATH: &str = "/v1/admin/mcp-tokens";

/// 一个 MCP 客户端的授权写在这个主体上，后面是它的名称。
const PRINCIPAL_PREFIX: &str = "external:mcp:";

pub struct McpTokens {
    hub: Arc<dyn HubAdmin>,
    hub_data_directory: PathBuf,
    /// 这台设备在 Hub 上的标识。`None`：Hub 就在这台设备上，那里签发的令牌不记设备。
    device: Option<String>,
    /// 就绪之后的补签与用户正在做的授权不能同时给一个客户端签发：先写下的那个令牌谁也没有，却还有效。
    turn: tokio::sync::Mutex<()>,
}

/// Hub 上的一个令牌。没有原文。
#[derive(Clone, Debug, Deserialize)]
struct Record {
    id: String,
    client: String,
    #[serde(default)]
    revoked_at: Option<String>,
    #[serde(default)]
    device_id: Option<String>,
    /// 令牌 SHA-256 的前 8 个字节（十六进制），用来认出手里的文件是哪一个。
    fingerprint: String,
}

/// 对一个客户端要做的事。
#[derive(Debug, PartialEq, Eq)]
enum Plan {
    /// 手里的令牌还有效。
    Keep,
    /// 它不在这台设备上：不签发，也不动它的令牌。
    LeaveToOtherDevice,
    /// 签发一个新的，再吊销它替换的。Hub 不保存原文，丢了只能重签。
    Issue { replacing: Vec<String> },
}

/// 为什么要令牌。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Need {
    /// 就绪之后的例行补签。
    Routine,
    /// 用户正在这台设备上给它授权。
    Requested,
    /// 同上，而且几台设备都用它（Amai Agent）：别处已经有令牌时，这里照样签发自己的一个。
    Shared,
}

fn plan(records: &[Record], client: &str, held: Option<&str>, device: Option<&str>, need: Need) -> Plan {
    let active: Vec<&Record> = active(records, client).collect();
    if active.iter().any(|record| held == Some(&record.fingerprint)) {
        return Plan::Keep;
    }
    let mine = active.iter().filter(|record| record.device_id.as_deref() == device);
    let mine: Vec<String> = mine.map(|record| record.id.clone()).collect();
    let (is_requested, issue) = (need != Need::Routine, |replacing| Plan::Issue { replacing });
    if !mine.is_empty() {
        return match held {
            // 文件里的已经失效：这个客户端在这台设备上，换掉。
            Some(_) => issue(mine),
            // 没有文件：令牌可能在别的机器上用着，不能作废它。
            None if is_requested => issue(Vec::new()),
            None => Plan::LeaveToOtherDevice,
        };
    }
    // 哪里都没有令牌时：从旧版本接管过来的授权只可能属于 Hub 所在的设备，别的设备等用户在它上面授权时才签发。
    let may_issue = active.is_empty() || need == Need::Shared;
    if may_issue && (is_requested || device.is_none()) { issue(Vec::new()) } else { Plan::LeaveToOtherDevice }
}

fn active<'a>(records: &'a [Record], client: &'a str) -> impl Iterator<Item = &'a Record> {
    records.iter().filter(move |record| record.client == client && record.revoked_at.is_none())
}

/// 主体是 MCP 客户端时，它的名称。
fn client_of(principal: &str) -> Option<&str> {
    principal.strip_prefix(PRINCIPAL_PREFIX).filter(|client| !client.is_empty())
}

/// Hub 接受的名称。它也是文件名的一部分，先检查再碰文件。
fn is_valid(client: &str) -> bool {
    client.len() <= 64 && client.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte))
}

/// 这个客户端的令牌在这台设备上的文件。外部 Agent 启动的转发程序从这里读。
pub fn file(hub_data_directory: &Path, client: &str) -> PathBuf {
    hub_data_directory.join("mcp-tokens").join(format!("{client}.token"))
}

impl McpTokens {
    pub const STEP: &str = "mcp-tokens";

    pub fn new(hub: Arc<dyn HubAdmin>, hub_data_directory: &Path, device: Option<String>) -> Self {
        Self { hub, hub_data_directory: hub_data_directory.to_owned(), device, turn: tokio::sync::Mutex::default() }
    }

    /// 有授权的客户端都要有能用的令牌：从旧版本接管过来的授权没有，不补上的话外部 Agent 升级之后连不上。
    pub fn step(self: &Arc<Self>, client: HubClient) -> Step {
        let tokens = self.clone();
        Step::new(Self::STEP, move || {
            let (tokens, client) = (tokens.clone(), client.clone());
            async move {
                let privacy = client.service(hub::PrivacyServiceClient::new);
                let grants = privacy.list_grants(hub::ListGrantsRequest::default()).await.map_err(HubError::from)?;
                tokens.ensure_all(&grants.into_owned().grants).await
            }
        })
    }

    /// 保存一条授权之前调用。主体是 MCP 客户端时，先让它在这台设备上有令牌。
    ///
    /// 先令牌后授权：令牌本身不带任何权限。反过来的话中途失败会留下没有令牌的授权，别的设备会以为它属于自己。
    pub async fn before_grant(&self, principal: &str) -> Result<(), SyncError> {
        let Some(client) = client_of(principal) else { return Ok(()) };
        if !is_valid(client) {
            // 与 Hub 自己的答复相同。
            let message = "invalid_client_name".to_owned();
            let refusal = HubCallError { code: ErrorCode::InvalidArgument, http_status: None, message };
            return Err(HubError::from(refusal).into());
        }
        self.ensure(client, Need::Requested).await
    }

    /// 几台设备都用的客户端：让它在这台设备上有自己的令牌，返回令牌。
    pub async fn ensure_shared(&self, client: &str) -> Result<String, SyncError> {
        self.ensure(client, Need::Shared).await?;
        Ok(tokio::fs::read_to_string(self.file(client)).await?.trim().to_owned())
    }

    /// 打开对外 MCP 的总开关：关着时没有哪个客户端读得到东西、做得了事。每个客户端能做什么仍由授权决定。
    pub async fn enable_mcp(&self) -> Result<(), HubError> {
        let change = json!({ "mcp_enabled": true });
        self.hub.admin(Method::PATCH, "/v1/admin/host-settings".to_owned(), Some(change)).await.map(drop)
    }

    /// 吊销一个主体的全部令牌（立即生效），删掉文件。不是 MCP 客户端时什么都不做。
    ///
    /// 在它一条授权也没有了之后调用：用户撤销的是这个 Agent 本身，它在哪台设备上都一样。
    pub async fn revoke_all(&self, principal: &str) -> Result<(), SyncError> {
        let Some(client) = client_of(principal).filter(|client| is_valid(client)) else { return Ok(()) };
        let _turn = self.turn.lock().await;
        for record in active(&self.records().await?, client) {
            self.revoke(&record.id).await?;
        }
        match tokio::fs::remove_file(self.file(client)).await {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error.into()),
            _ => Ok(()),
        }
    }

    /// 别的设备上有这个客户端能用的令牌。
    pub async fn is_used_elsewhere(&self, client: &str) -> Result<bool, SyncError> {
        let records = self.records().await?;
        Ok(active(&records, client).any(|record| record.device_id != self.device))
    }

    /// 这个客户端有能用的令牌，但都签发给了别的设备：授权对那里的 Agent 生效，不是这台设备上的。
    pub async fn is_on_another_device(&self, principal: &str) -> Result<bool, SyncError> {
        let Some(client) = client_of(principal) else { return Ok(false) };
        let records = self.records().await?;
        let mut devices = active(&records, client).map(|record| &record.device_id).peekable();
        Ok(devices.peek().is_some() && devices.all(|device| *device != self.device))
    }

    /// 一个客户端没有做成不耽误其余的；返回第一个错误，整步稍后重做，已经做好的不会再动。
    async fn ensure_all(&self, grants: &[hub::AccessGrant]) -> Result<(), SyncError> {
        let clients: BTreeSet<&str> = grants.iter().filter_map(|grant| client_of(&grant.principal)).collect();
        let mut result = Ok(());
        // 名称不合规则的签发不了，重试也一样。
        for client in clients.into_iter().filter(|client| is_valid(client)) {
            result = result.and(self.ensure(client, Need::Routine).await);
        }
        result
    }

    async fn ensure(&self, client: &str, need: Need) -> Result<(), SyncError> {
        let _turn = self.turn.lock().await;
        let records = self.records().await?;
        let held = fingerprint(&self.file(client)).await;
        let plan = plan(&records, client, held.as_deref(), self.device.as_deref(), need);
        let Plan::Issue { replacing } = plan else { return Ok(()) };
        let token = self.issue(client).await?;
        self.write(client, &token)?;
        for id in replacing {
            self.revoke(&id).await?;
        }
        Ok(())
    }

    fn file(&self, client: &str) -> PathBuf {
        file(&self.hub_data_directory, client)
    }

    /// 只有当前用户读得到：Unix 上是文件与目录的权限；Windows 上这个目录在用户自己的目录里，别的用户本来就没有权限，
    /// 新建的文件继承它的访问控制，不另外设置。
    fn write(&self, client: &str, token: &str) -> io::Result<()> {
        let file = self.file(client);
        if let Some(directory) = file.parent() {
            files::create_private_directory(directory)?;
            #[cfg(unix)]
            std::fs::set_permissions(directory, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
        }
        files::replace_durably(&file, format!("{token}\n").as_bytes())
    }

    // MARK: 管理端点

    async fn records(&self) -> Result<Vec<Record>, HubError> {
        admin::decode(&self.hub.admin(Method::GET, PATH.to_owned(), None).await?)
    }

    async fn issue(&self, client: &str) -> Result<String, HubError> {
        #[derive(Deserialize)]
        struct Issued {
            token: String,
        }
        let issued = self.hub.admin(Method::POST, PATH.to_owned(), Some(json!({ "client": client }))).await?;
        Ok(admin::decode::<Issued>(&issued)?.token)
    }

    async fn revoke(&self, id: &str) -> Result<(), HubError> {
        match self.hub.admin(Method::DELETE, format!("{PATH}/{id}"), None).await {
            // 已经不在了：别处吊销过。
            Err(error) if error.code() == Some(ErrorCode::NotFound) => Ok(()),
            result => result.map(drop),
        }
    }
}

/// 令牌文件里那个令牌的指纹。没有文件、读不出来时为 `None`。
async fn fingerprint(file: &Path) -> Option<String> {
    let text = tokio::fs::read_to_string(file).await.ok()?;
    let token = text.trim();
    (!token.is_empty()).then(|| hex::encode(&Sha256::digest(token)[..8]))
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use bytes::Bytes;
    use futures::future::BoxFuture;
    use serde_json::Value;

    use super::*;

    fn record(id: &str, device: Option<&str>, fingerprint: &str) -> Record {
        Record {
            id: id.into(),
            client: "claude-code".into(),
            revoked_at: None,
            device_id: device.map(Into::into),
            fingerprint: fingerprint.into(),
        }
    }

    fn issue(replacing: &[&str]) -> Plan {
        Plan::Issue { replacing: replacing.iter().map(|id| (*id).to_owned()).collect() }
    }

    #[test]
    fn a_client_belongs_to_the_devices_its_tokens_were_issued_to() {
        let (here, laptop) = (record("1", None, "f1"), record("2", Some("laptop"), "f2"));
        let both = [here.clone(), laptop.clone()];
        let plan = |records: &[Record], held, device, need| plan(records, "claude-code", held, device, need);
        use Need::{Requested, Routine, Shared};
        // 手里的令牌还有效，不管记在哪台设备上（重新配对之后设备的标识会变）。
        assert_eq!(plan(&both, Some("f1"), None, Routine), Plan::Keep);
        assert_eq!(plan(&both, Some("f2"), Some("laptop-again"), Routine), Plan::Keep);
        // 只在别的设备上有。
        assert_eq!(plan(&both[1..], None, None, Routine), Plan::LeaveToOtherDevice);
        assert_eq!(plan(&both[..1], None, Some("laptop"), Requested), Plan::LeaveToOtherDevice);
        // 文件里是一个没有用的：只换掉自己的。
        assert_eq!(plan(&both, Some("gone"), None, Routine), issue(&["1"]));
        assert_eq!(plan(&both, Some("gone"), Some("laptop"), Routine), issue(&["2"]));
        // 没有文件：令牌可能在没有应用的机器上用着。用户要在这里用它时，另外签发一个。
        assert_eq!(plan(&both, None, None, Routine), Plan::LeaveToOtherDevice);
        assert_eq!(plan(&both, None, None, Requested), issue(&[]));
        // 哪里都没有。
        assert_eq!(plan(&[], None, None, Routine), issue(&[]));
        assert_eq!(plan(&[], None, Some("laptop"), Routine), Plan::LeaveToOtherDevice);
        assert_eq!(plan(&[], None, Some("laptop"), Requested), issue(&[]));
        // 几台设备都用的，各有各的。
        assert_eq!(plan(&both[..1], None, Some("laptop"), Shared), issue(&[]));
        // 吊销过的与别的客户端的不算。
        let revoked = Record { revoked_at: Some("2026-12-01T00:00:00Z".into()), ..here.clone() };
        let other = Record { client: "codex".into(), ..here };
        assert_eq!(plan(&[revoked, other], Some("f1"), None, Routine), issue(&[]));
    }

    /// 真的签发、记录与吊销的 Hub；签发的请求都来自 `caller`。
    #[derive(Default)]
    struct TokenHub {
        caller: Option<String>,
        tokens: Mutex<Vec<(String, Value)>>,
        /// 给这个客户端签发时失败。
        broken: Option<&'static str>,
    }

    impl TokenHub {
        fn add(&self, client: &str, device: Option<&str>) -> String {
            let mut tokens = self.tokens.lock().unwrap();
            let token = format!("synthetic-token-{}", tokens.len() + 1);
            let fingerprint = hex::encode(&Sha256::digest(&token)[..8]);
            let record = json!({
                "id": (tokens.len() + 1).to_string(), "client": client, "created_at": "2026-12-27T00:00:00Z",
                "device_id": device, "fingerprint": fingerprint,
            });
            tokens.push((token.clone(), record));
            token
        }

        fn active(&self) -> Vec<String> {
            let tokens = self.tokens.lock().unwrap();
            let active = tokens.iter().filter(|(_, record)| record.get("revoked_at").is_none());
            active.map(|(token, _)| token.clone()).collect()
        }

        fn answer(&self, method: &Method, path: &str, body: Option<Value>) -> Result<Value, HubError> {
            if method == Method::GET {
                return Ok(self.tokens.lock().unwrap().iter().map(|(_, record)| record.clone()).collect());
            }
            if method == Method::POST {
                let client = body.unwrap()["client"].as_str().unwrap().to_owned();
                if self.broken == Some(client.as_str()) {
                    return Err(HubCallError::from_http(http::StatusCode::SERVICE_UNAVAILABLE, b"").into());
                }
                return Ok(json!({ "token": self.add(&client, self.caller.as_deref()), "url": "unix:/synthetic" }));
            }
            let id = path.rsplit('/').next().unwrap();
            let mut tokens = self.tokens.lock().unwrap();
            match tokens.iter_mut().find(|(_, record)| record["id"] == id && record.get("revoked_at").is_none()) {
                Some((_, record)) => record["revoked_at"] = json!("2026-12-27T00:00:01Z"),
                None => return Err(HubCallError::from_http(http::StatusCode::NOT_FOUND, b"").into()),
            }
            Ok(json!({ "revoked": true }))
        }
    }

    impl HubAdmin for TokenHub {
        fn admin(
            &self,
            method: Method,
            path: String,
            body: Option<Value>,
        ) -> BoxFuture<'static, Result<Bytes, HubError>> {
            let answer = self.answer(&method, &path, body).map(|answer| Bytes::from(answer.to_string()));
            Box::pin(async move { answer })
        }
    }

    fn grants(clients: &[&str]) -> Vec<hub::AccessGrant> {
        let grant = |principal: String| hub::AccessGrant { principal, ..Default::default() };
        clients.iter().map(|client| grant(format!("external:mcp:{client}"))).collect()
    }

    fn held(tokens: &McpTokens, client: &str) -> Option<String> {
        std::fs::read_to_string(tokens.file(client)).ok()
    }

    #[tokio::test]
    async fn granted_clients_get_one_token_and_a_stale_file_gets_a_new_one() {
        let directory = tempfile::tempdir().unwrap();
        let hub = Arc::new(TokenHub::default());
        let elsewhere = hub.add("laptop-agent", Some("laptop"));
        let tokens = McpTokens::new(hub.clone(), directory.path(), None);
        let mut all = grants(&["claude-code", "codex", "codex", "laptop-agent", "", "../../escape", "no spaces"]);
        all.push(hub::AccessGrant { principal: "assistant".into(), ..Default::default() });
        all.push(hub::AccessGrant { principal: "external:other".into(), ..Default::default() });

        tokens.ensure_all(&all).await.unwrap();
        let first = hub.active();
        assert_eq!(first.len(), 3, "one for each valid client on this device, and the one elsewhere is kept");
        assert_eq!(held(&tokens, "claude-code"), Some(format!("{}\n", first[1])));
        assert_eq!(held(&tokens, "laptop-agent"), None);
        tokens.ensure_all(&all).await.unwrap();
        assert_eq!(hub.active(), first);

        std::fs::remove_file(tokens.file("codex")).unwrap();
        std::fs::write(tokens.file("claude-code"), "stale").unwrap();
        tokens.ensure_all(&all).await.unwrap();
        let second = hub.active();
        assert_eq!(
            second[..2],
            [elsewhere, first[2].clone()],
            "a token without a file may be in use on another machine"
        );
        assert_eq!((second.len(), held(&tokens, "claude-code")), (3, Some(format!("{}\n", second[2]))));
        assert_eq!(held(&tokens, "codex"), None);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
            let file = tokens.file("claude-code");
            assert_eq!((mode(file.parent().unwrap()), mode(&file)), (0o700, 0o600));
        }
    }

    #[tokio::test]
    async fn one_client_that_cannot_be_served_does_not_hold_up_the_others() {
        let directory = tempfile::tempdir().unwrap();
        let hub = Arc::new(TokenHub { broken: Some("claude-code"), ..Default::default() });
        let tokens = McpTokens::new(hub.clone(), directory.path(), None);
        assert!(tokens.ensure_all(&grants(&["claude-code", "codex"])).await.is_err());
        assert!(held(&tokens, "claude-code").is_none() && held(&tokens, "codex").is_some());
    }

    #[tokio::test]
    async fn the_user_grants_and_withdraws_on_this_device() {
        let directory = tempfile::tempdir().unwrap();
        let hub = Arc::new(TokenHub { caller: Some("laptop".into()), ..Default::default() });
        let tokens = McpTokens::new(hub.clone(), directory.path(), Some("laptop".into()));
        tokens.ensure_all(&grants(&["codex"])).await.unwrap();
        assert!(hub.active().is_empty(), "a grant without a token belongs to the hub's own device");

        tokens.before_grant("external:mcp:codex").await.unwrap();
        tokens.before_grant("assistant").await.unwrap();
        assert_eq!(held(&tokens, "codex"), Some(format!("{}\n", hub.active()[0])));
        assert!(!tokens.is_on_another_device("external:mcp:codex").await.unwrap());
        let refused = tokens.before_grant("external:mcp:../escape").await.unwrap_err();
        assert!(matches!(refused, SyncError::Hub(error) if error.code() == Some(ErrorCode::InvalidArgument)));

        // 撤销之后，各台设备上的都吊销。
        hub.add("codex", Some("desk"));
        let other = hub.add("claude-code", Some("desk"));
        tokens.revoke_all("external:mcp:codex").await.unwrap();
        assert_eq!((hub.active(), held(&tokens, "codex")), (vec![other], None));
        tokens.revoke_all("external:mcp:codex").await.unwrap();
        tokens.revoke_all("assistant").await.unwrap();
    }

    #[tokio::test]
    async fn an_agent_used_from_several_devices_has_a_token_on_each() {
        let directory = tempfile::tempdir().unwrap();
        let hub = Arc::new(TokenHub { caller: Some("laptop".into()), ..Default::default() });
        let first = hub.add("amai-agent", None);
        let tokens = McpTokens::new(hub.clone(), directory.path(), Some("laptop".into()));
        assert!(tokens.is_used_elsewhere("amai-agent").await.unwrap());
        let own = tokens.ensure_shared("amai-agent").await.unwrap();
        assert_eq!(hub.active(), [first, own.clone()]);
        assert_eq!(tokens.ensure_shared("amai-agent").await.unwrap(), own);

        tokens.revoke_all("external:mcp:amai-agent").await.unwrap();
        tokens.ensure_shared("amai-agent").await.unwrap();
        assert!(!tokens.is_used_elsewhere("amai-agent").await.unwrap());
    }

    #[tokio::test]
    async fn an_agent_on_another_device_is_recognised() {
        let directory = tempfile::tempdir().unwrap();
        let hub = Arc::new(TokenHub::default());
        let tokens = McpTokens::new(hub.clone(), directory.path(), None);
        assert!(!tokens.is_on_another_device("external:mcp:codex").await.unwrap());
        hub.add("codex", Some("laptop"));
        assert!(tokens.is_on_another_device("external:mcp:codex").await.unwrap());
        hub.add("codex", None);
        assert!(!tokens.is_on_another_device("external:mcp:codex").await.unwrap());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn simultaneous_requests_for_one_client_issue_one_token() {
        let directory = tempfile::tempdir().unwrap();
        let hub = Arc::new(TokenHub::default());
        let tokens = Arc::new(McpTokens::new(hub.clone(), directory.path(), None));
        let requests = (0..8).map(|_| {
            let tokens = tokens.clone();
            tokio::spawn(async move { tokens.before_grant("external:mcp:codex").await })
        });
        for result in futures::future::join_all(requests).await {
            result.unwrap().unwrap();
        }
        assert_eq!(hub.active().len(), 1);
        assert_eq!(held(&tokens, "codex"), Some(format!("{}\n", hub.active()[0])));
    }
}
