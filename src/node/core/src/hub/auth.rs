//! 给请求提供访问令牌：本机的引导令牌，或用设备密钥登录换来的短期令牌（session.proto）。

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub::{CreateChallengeRequest, LoginRequest, PairRequest, SessionServiceClient};
use connectrpc::ErrorCode;
use futures::FutureExt;
use futures::future::{BoxFuture, Shared};
use http::HeaderValue;
use jiff::Timestamp;

use super::client::HubClient;
use super::errors::{HubAuthError, HubCallError, HubError, HubTransportError};
use super::keys::{DeviceIdentity, DeviceKey, DeviceKeyStore};
use crate::clock::Clock;

/// 访问令牌。只在内存里，不出现在 `Debug`、日志与错误里。
#[derive(Clone, PartialEq, Eq)]
pub struct AccessToken(HeaderValue);

impl AccessToken {
    /// 不能放进请求头的取值不是令牌。
    pub fn new(token: &str) -> Option<Self> {
        if token.is_empty() {
            return None;
        }
        let mut header = HeaderValue::try_from(format!("Bearer {token}")).ok()?;
        // HTTP 库的调试输出不显示标了敏感的头。
        header.set_sensitive(true);
        Some(Self(header))
    }

    pub(super) fn header(&self) -> HeaderValue {
        self.0.clone()
    }
}

impl std::fmt::Debug for AccessToken {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("AccessToken(…)")
    }
}

/// 给请求提供访问令牌。
pub trait HubAuthenticator: Send + Sync {
    /// 每个请求之前取一次。`rejected` 是刚被 Hub 拒绝的令牌：给一个新的。
    fn token<'a>(
        &'a self,
        hub: &'a HubClient,
        rejected: Option<&'a AccessToken>,
    ) -> BoxFuture<'a, Result<AccessToken, HubError>>;
}

/// 只做不需要令牌的调用：握手、配对。
pub struct NoAuthenticator;

impl HubAuthenticator for NoAuthenticator {
    fn token<'a>(
        &'a self,
        _hub: &'a HubClient,
        _rejected: Option<&'a AccessToken>,
    ) -> BoxFuture<'a, Result<AccessToken, HubError>> {
        async { Err(HubAuthError::NotPaired.into()) }.boxed()
    }
}

/// 同机的引导令牌：Hub 写在数据目录里，只有同一个用户读得到，也只在本机的连接上有效。
///
/// Hub 每次启动都可能换一个，被拒绝时重新读文件。
pub struct LocalTokenAuthenticator {
    file: PathBuf,
    cached: Mutex<Option<AccessToken>>,
}

impl LocalTokenAuthenticator {
    pub const FILE_NAME: &str = "local-token";

    pub fn new(hub_data_directory: &Path) -> Self {
        Self { file: hub_data_directory.join(Self::FILE_NAME), cached: Mutex::default() }
    }

    async fn current(&self, rejected: Option<&AccessToken>) -> Result<AccessToken, HubAuthError> {
        if let Some(token) = &*self.cached.lock().unwrap()
            && Some(token) != rejected
        {
            return Ok(token.clone());
        }
        let text = tokio::fs::read_to_string(&self.file).await.map_err(|error| {
            HubAuthError::LocalTokenUnavailable(match error.kind() {
                std::io::ErrorKind::NotFound => "no token file",
                std::io::ErrorKind::PermissionDenied => "permission denied",
                _ => "the token file is not readable",
            })
        })?;
        let token =
            AccessToken::new(text.trim()).ok_or(HubAuthError::LocalTokenUnavailable("the token file is not valid"))?;
        *self.cached.lock().unwrap() = Some(token.clone());
        Ok(token)
    }

    /// 用引导令牌发一个管理请求。被拒绝时重新读一次令牌再试；第二次的 401 原样返回。
    async fn post(
        &self,
        hub: &HubClient,
        path: &str,
        body: &serde_json::Value,
    ) -> Result<http::Response<bytes::Bytes>, HubError> {
        let token = self.current(None).await?;
        let response = hub.post_with_token(path, token.clone(), body).await?;
        if response.status() != http::StatusCode::UNAUTHORIZED {
            return Ok(response);
        }
        hub.post_with_token(path, self.current(Some(&token)).await?, body).await
    }
}

impl HubAuthenticator for LocalTokenAuthenticator {
    fn token<'a>(
        &'a self,
        _hub: &'a HubClient,
        rejected: Option<&'a AccessToken>,
    ) -> BoxFuture<'a, Result<AccessToken, HubError>> {
        async move { Ok(self.current(rejected).await?) }.boxed()
    }
}

/// 配对时要输入的代码：一次性配对码，或配对请求的验证码。
#[derive(Clone, PartialEq, Eq)]
pub struct PairingCode(String);

impl PairingCode {
    pub fn new(typed: impl Into<String>) -> Self {
        Self(typed.into())
    }

    pub(super) fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for PairingCode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PairingCode(…)")
    }
}

/// 没有设备身份时怎样登记这台设备。
pub enum Enrollment {
    /// 同机：用引导令牌向 Hub 要一个一次性配对码，再用它配对。用户不需要做任何事。
    Local(LocalTokenAuthenticator),
    /// 用一次性配对码。角色由签发它的一方决定。
    Code(PairingCode),
    /// 不登记：没有身份就是没有配对。其他设备上的 Hub 都是这样，配对在 [`super::pairing`] 里完成。
    None,
}

/// 这台设备怎样介绍自己。只用来在设备列表里显示。
#[derive(Clone, Debug)]
pub struct DeviceDescription {
    pub name: String,
    /// 契约里的平台名：`macos`、`windows`。
    pub platform: &'static str,
}

/// 同机的 Node 既采集又是界面：上报要 `sensor`，其余的都要 `owner`。
const LOCAL_ROLES: [&str; 2] = ["sensor", "owner"];

/// 用设备密钥登录：对 Hub 的一次性随机数签名，换取短期令牌。
///
/// 令牌在过期之前换新；被 Hub 拒绝时重新登录。同一时刻只有一次登录，其余的请求等它的结果。
pub struct DeviceKeyAuthenticator(Arc<Inner>);

struct Inner {
    keys: DeviceKeyStore,
    enrollment: Enrollment,
    device: DeviceDescription,
    clock: Arc<dyn Clock>,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    session: Option<Session>,
    signing_in: Option<Shared<BoxFuture<'static, Result<AccessToken, HubError>>>>,
    /// 本次运行里已经确认过角色齐全的设备标识。
    roles_confirmed: Option<String>,
}

struct Session {
    token: AccessToken,
    renew_at: Timestamp,
}

impl DeviceKeyAuthenticator {
    pub fn new(keys: DeviceKeyStore, enrollment: Enrollment, device: DeviceDescription, clock: Arc<dyn Clock>) -> Self {
        Self(Arc::new(Inner { keys, enrollment, device, clock, state: Mutex::default() }))
    }

    /// 这台设备在 Hub 上的标识；还没有配对过时为 `None`。
    pub async fn device_id(&self) -> Result<Option<String>, HubAuthError> {
        Ok(self.0.keys.load().await?.map(|identity| identity.device_id))
    }
}

impl HubAuthenticator for DeviceKeyAuthenticator {
    fn token<'a>(
        &'a self,
        hub: &'a HubClient,
        rejected: Option<&'a AccessToken>,
    ) -> BoxFuture<'a, Result<AccessToken, HubError>> {
        async move {
            let signing_in = {
                let mut state = self.0.state.lock().unwrap();
                if let Some(session) = &state.session
                    && Some(&session.token) != rejected
                    && self.0.clock.now() < session.renew_at
                {
                    return Ok(session.token.clone());
                }
                match &state.signing_in {
                    // 已经有结果的那一次不再算数：登录的任务意外中止时，它自己来不及把这里清掉。
                    Some(running) if running.peek().is_none() => running.clone(),
                    _ => {
                        // 单独的任务：发起它的请求被取消时照常做完。配对做到一半停下，Hub 上会留下一台没有人用的设备。
                        let task = tokio::spawn(Inner::sign_in(self.0.clone(), hub.clone()));
                        let running = async move { task.await.unwrap_or(Err(HubTransportError::Closed.into())) };
                        let running = running.boxed().shared();
                        state.signing_in = Some(running.clone());
                        running
                    }
                }
            };
            signing_in.await
        }
        .boxed()
    }
}

impl Inner {
    async fn sign_in(self: Arc<Self>, hub: HubClient) -> Result<AccessToken, HubError> {
        let result = self.identify_and_log_in(&hub).await;
        let mut state = self.state.lock().unwrap();
        state.signing_in = None;
        state.session = None;
        match result {
            Ok(session) => {
                let token = session.token.clone();
                state.session = Some(session);
                Ok(token)
            }
            Err(error) => {
                tracing::warn!(target: "hub.auth", %error, "signing in to the hub failed");
                Err(error)
            }
        }
    }

    async fn identify_and_log_in(&self, hub: &HubClient) -> Result<Session, HubError> {
        let Some(identity) = self.keys.load().await? else {
            let identity = self.enroll(hub).await?;
            return self.log_in(hub, &identity).await;
        };
        self.confirm_roles(hub, &identity.device_id).await?;
        match self.log_in(hub, &identity).await {
            // Hub 上已经没有这台设备（被吊销，或数据目录换过）。同机时重新登记一次；其他情况要用户重新配对，身份留着。
            Err(HubError::Auth(HubAuthError::Rejected(error)))
                if error.code == ErrorCode::Unauthenticated && matches!(self.enrollment, Enrollment::Local(_)) =>
            {
                self.keys.delete().await?;
                let identity = self.enroll(hub).await?;
                self.log_in(hub, &identity).await
            }
            result => result,
        }
    }

    async fn log_in(&self, hub: &HubClient, identity: &DeviceIdentity) -> Result<Session, HubError> {
        let service = hub.service(SessionServiceClient::new);
        let device_id = identity.device_id.clone();
        let challenge = CreateChallengeRequest { device_id: device_id.clone(), ..Default::default() };
        let nonce = service.create_challenge(challenge).await.map_err(rejected)?.into_owned().nonce;
        let signature = identity.key.sign(&nonce);
        let request = LoginRequest { device_id, nonce, signature, ..Default::default() };
        let login = service.login(request).await.map_err(rejected)?.into_owned();
        let token = AccessToken::new(&login.access_token).ok_or(HubTransportError::Malformed("access token"))?;
        Ok(Session { token, renew_at: self.clock.now() + renewal(login.expires_in_seconds) })
    }

    /// 登记一把新的密钥，保存 Hub 给的标识。
    async fn enroll(&self, hub: &HubClient) -> Result<DeviceIdentity, HubError> {
        let code = match &self.enrollment {
            Enrollment::Local(local) => local_pairing_code(hub, local).await?,
            Enrollment::Code(code) => code.clone(),
            Enrollment::None => return Err(HubAuthError::NotPaired.into()),
        };
        let key = DeviceKey::generate();
        let request = PairRequest {
            pairing_code: code.as_str().to_owned(),
            device_public_key: key.public_key(),
            device_name: self.device.name.clone(),
            platform: self.device.platform.into(),
            ..Default::default()
        };
        let paired = hub.service(SessionServiceClient::new).pair(request).await.map_err(rejected)?.into_owned();
        let identity = DeviceIdentity { device_id: paired.device_id, key };
        self.keys.save(&identity).await?;
        // 刚登记的设备已经有申请的全部角色。
        self.state.lock().unwrap().roles_confirmed = Some(identity.device_id.clone());
        Ok(identity)
    }

    /// 同机的设备第一次登录之前，确认它有 [`LOCAL_ROLES`] 里的全部角色，缺的补上：v0.3 登记的设备只有 `owner`，不能上报。
    /// 这样不必重新配对，也不在 Hub 上留下废弃的设备。每次运行确认一次。
    ///
    /// 只有 Hub 暂时不可用时算失败，下一次登录再确认；其余情况不妨碍用设备密钥登录。
    async fn confirm_roles(&self, hub: &HubClient, device_id: &str) -> Result<(), HubError> {
        let Enrollment::Local(local) = &self.enrollment else { return Ok(()) };
        if self.state.lock().unwrap().roles_confirmed.as_deref() == Some(device_id) {
            return Ok(());
        }
        let path = format!("/v1/admin/devices/{device_id}/roles");
        let response = match local.post(hub, &path, &serde_json::json!({ "roles": LOCAL_ROLES })).await {
            Ok(response) => response,
            Err(HubError::Auth(error)) => {
                tracing::warn!(target: "hub.auth", %error, "could not confirm the device roles");
                return Ok(());
            }
            Err(error) => return Err(error),
        };
        let status = response.status();
        if status.is_server_error() {
            return Err(HubAuthError::Rejected(HubCallError::from_http(status, response.body())).into());
        }
        if status == http::StatusCode::UNAUTHORIZED {
            tracing::warn!(target: "hub.auth", "could not confirm the device roles: the local token was rejected");
            return Ok(());
        }
        if !status.is_success() {
            // 404：设备已经不在 Hub 上，接下来的登录会被拒绝并重新登记；也可能是没有这个端点的旧 Hub。
            tracing::info!(target: "hub.auth", status = status.as_u16(), "the hub did not confirm the device roles");
        }
        self.state.lock().unwrap().roles_confirmed = Some(device_id.to_owned());
        Ok(())
    }
}

/// 用引导令牌要一个一次性配对码。
async fn local_pairing_code(hub: &HubClient, local: &LocalTokenAuthenticator) -> Result<PairingCode, HubError> {
    #[derive(serde::Deserialize)]
    struct Issued {
        pairing_code: String,
    }
    let body = serde_json::json!({ "roles": LOCAL_ROLES });
    let response = local.post(hub, "/v1/admin/pairing-codes", &body).await?;
    if !response.status().is_success() {
        return Err(HubAuthError::Rejected(HubCallError::from_http(response.status(), response.body())).into());
    }
    let issued: Issued =
        serde_json::from_slice(response.body()).map_err(|_| HubTransportError::Malformed("pairing code"))?;
    Ok(PairingCode(issued.pairing_code))
}

/// Hub 拒绝了登录或登记：是认证的失败，不是普通调用的失败。
fn rejected(error: connectrpc::ConnectError) -> HubError {
    match HubError::from(error) {
        HubError::Call(error) => HubAuthError::Rejected(error).into(),
        other => other,
    }
}

/// 拿到令牌之后多久换新的：剩下不到有效期的五分之一、或不到一分钟时。有效期很短时至多提前一半。
fn renewal(expires_in_seconds: i64) -> Duration {
    let lifetime = u64::try_from(expires_in_seconds).unwrap_or(0).max(1);
    let margin = (lifetime / 5).max((lifetime / 2).min(60));
    Duration::from_secs((lifetime - margin).max(1))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tokens_and_codes_do_not_show_in_debug_output() {
        let token = AccessToken::new("secret-token").unwrap();
        assert_eq!(format!("{token:?} {:?}", PairingCode::new("K7QM-3XPD")), "AccessToken(…) PairingCode(…)");
        assert!(!format!("{:?}", token.header()).contains("secret"));
        assert!(AccessToken::new("").is_none() && AccessToken::new("two\nlines").is_none());
    }

    #[test]
    fn a_token_is_renewed_before_it_expires() {
        assert_eq!(renewal(900), Duration::from_secs(720));
        assert_eq!(renewal(100), Duration::from_secs(50));
        assert_eq!(renewal(1), Duration::from_secs(1));
        assert_eq!(renewal(-5), Duration::from_secs(1));
    }
}
