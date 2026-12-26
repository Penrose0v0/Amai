//! Windows：下载签过名的安装包，用编译进来的公钥核对，应用收尾之后运行它；安装程序替换文件，再重新打开应用。
//!
//! 公钥与发布地址在 `tauri.conf.json` 的 `plugins.updater` 里，由打包的配置给出（`scripts/node/`）。没有它们的构建（开发）
//! 不能原地升级，只查有没有新版本，引导到下载页面。

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use amai_node_core::update::{LATEST_RELEASE_API, ReleaseFeed, is_newer};
use bytes::Bytes;
use futures::future::BoxFuture;
use serde::{Deserialize, Serialize};
use tauri::AppHandle;
use tauri_plugin_updater::{Update, UpdaterExt};

use super::{Installer, Launch, UpdateFailure};

const CHECK_TIMEOUT: Duration = Duration::from_secs(15);
/// 安装包有几十 MB，网速慢时也要下得完；断了会更早报错。
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(30 * 60);

pub(crate) struct SystemInstaller {
    app: AppHandle,
    record: Record,
    running_version: String,
}

/// 构建时有没有给出公钥与发布地址。没有时不能装上升级插件：它要求配置完整。
pub(crate) fn is_configured(config: &tauri::Config) -> bool {
    config.plugins.0.contains_key("updater")
}

impl SystemInstaller {
    pub fn new(app: AppHandle, state_directory: &Path, running_version: &str) -> Self {
        Self { app, record: Record(state_directory.join("update.json")), running_version: running_version.to_owned() }
    }

    async fn check(&self, timeout: Duration) -> tauri_plugin_updater::Result<Option<Update>> {
        self.app.updater_builder().timeout(timeout).build()?.check().await
    }
}

impl Installer for SystemInstaller {
    fn can_install(&self) -> bool {
        is_configured(self.app.config())
    }

    fn take_failure(&self) -> Option<UpdateFailure> {
        self.record.take_failure(&self.running_version)
    }

    fn prepare(&self, version: &str) -> BoxFuture<'_, Result<Launch, String>> {
        let wanted = version.to_owned();
        Box::pin(async move {
            // 重新取一次：上次检查可能是几小时之前，这期间又发布了新的。
            let update = match self.check(DOWNLOAD_TIMEOUT).await {
                Ok(Some(update)) => update,
                Ok(None) => return Err(format!("v{wanted} is no longer offered")),
                Err(error) => return Err(error.to_string()),
            };
            // 下载完核对签名；签名不对时这里就失败。
            let installer = update.download(|_, _| {}, || {}).await.map_err(|error| error.to_string())?;
            let record = self.record.clone();
            let launch = move || {
                record.begin(&update.version).map_err(|error| error.to_string())?;
                // 成功时不返回：启动安装程序之后，插件结束这个进程。
                update.install(installer).map_err(|error| error.to_string())
            };
            Ok(Box::new(launch) as Launch)
        })
    }
}

impl ReleaseFeed for SystemInstaller {
    /// 能原地升级时问发布地址：只提示装得上的版本。
    fn latest_release(&self) -> BoxFuture<'_, Option<Bytes>> {
        Box::pin(async {
            if !self.can_install() {
                return latest_published().await;
            }
            match self.check(CHECK_TIMEOUT).await {
                Ok(update) => {
                    // 没有新的时，"最新"就是正在运行的这个。
                    let version = update.map_or_else(|| self.running_version.clone(), |update| update.version);
                    Some(Bytes::from(serde_json::json!({ "tag_name": version }).to_string()))
                }
                Err(error) => {
                    tracing::info!(%error, "the update feed did not answer");
                    None
                }
            }
        })
    }
}

/// 开发构建：只问 GitHub 上最新的正式版本是多少。
async fn latest_published() -> Option<Bytes> {
    // 已经有人装过时返回错误，用已有的那个。
    #[expect(deprecated, reason = "the provider the whole app uses; it only lacks post-quantum key exchange")]
    let _ = rustls::crypto::ring::default_provider().install_default();
    let client = reqwest::Client::builder().timeout(CHECK_TIMEOUT).user_agent("amai-node").build().ok()?;
    let response = client.get(LATEST_RELEASE_API).header("Accept", "application/vnd.github+json").send().await.ok()?;
    if response.status() != reqwest::StatusCode::OK {
        return None;
    }
    response.bytes().await.ok()
}

// MARK: 升级的记录

/// 要升级到哪个版本，写在状态目录里。安装程序不会告诉应用结果：重新打开之后，版本没有变新就是没有成功。
#[derive(Clone, Debug)]
struct Record(PathBuf);

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Pending {
    target_version: String,
}

impl Record {
    fn begin(&self, target: &str) -> io::Result<()> {
        fs::write(&self.0, serde_json::to_vec(&Pending { target_version: target.to_owned() })?)
    }

    fn take_failure(&self, running: &str) -> Option<UpdateFailure> {
        let pending = fs::read(&self.0).ok()?;
        if let Err(error) = fs::remove_file(&self.0) {
            tracing::warn!(kind = ?error.kind(), "the upgrade record could not be removed");
        }
        let target = serde_json::from_slice::<Pending>(&pending).ok()?.target_version;
        is_newer(&target, running).then(|| UpdateFailure { version: target, detail: String::new() })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_upgrade_failed_when_the_version_did_not_change() {
        let directory = tempfile::tempdir().unwrap();
        let record = Record(directory.path().join("update.json"));
        assert_eq!(record.take_failure("0.5.0"), None);

        record.begin("0.6.0").unwrap();
        assert_eq!(record.take_failure("0.6.0"), None);

        record.begin("0.6.0").unwrap();
        let failure = UpdateFailure { version: "0.6.0".into(), detail: String::new() };
        assert_eq!(record.take_failure("0.5.0"), Some(failure));
        // 只说一次。
        assert_eq!(record.take_failure("0.5.0"), None);
    }
}
