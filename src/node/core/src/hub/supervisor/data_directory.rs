//! 数据目录现在归谁用。
//!
//! Hub 运行期间持有 `host.lock`，接管、恢复备份时也用它；进程死亡时由系统放开。运行中的 Hub 把自己写进 `host.json`，
//! 升级数据库期间还没有端点可以连接，把进度写进 `host-startup.json`。

use std::fs::{self, File, TryLockError};
use std::path::Path;

use serde::Deserialize;
use serde::de::DeserializeOwned;

use super::HubProcessPhase;
use crate::instance::HubLayout;

/// 有别的进程在使用它。
pub(super) fn in_use(data_directory: &Path) -> bool {
    // 没有这个文件：还没有 Hub 在这里运行过。
    let Ok(file) = File::options().read(true).write(true).open(data_directory.join("host.lock")) else { return false };
    match file.try_lock() {
        Ok(()) => {
            // 明确地放开：Windows 上只关掉文件的话，系统什么时候放开锁没有保证。
            let _ = file.unlock();
            false
        }
        Err(error) => matches!(error, TryLockError::WouldBlock),
    }
}

/// Hub 升级数据库的进度，期间至少每秒更新一次。Hub 被强行结束时文件会留下，所以只有变化的才算数。
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub(super) struct UpgradeProgress {
    pub pid: u32,
    pub percent: i32,
    updated_at: String,
}

impl UpgradeProgress {
    pub fn read(data_directory: &Path) -> Option<Self> {
        read_json(&data_directory.join("host-startup.json"))
    }

    pub fn phase(&self) -> HubProcessPhase {
        HubProcessPhase::UpgradingDatabase { percent: self.percent }
    }
}

/// 运行中的 Hub。
#[cfg_attr(not(unix), expect(dead_code, reason = "只有给进程发信号之前才要核对它是谁"))]
#[derive(Deserialize)]
struct RuntimeInfo {
    pid: u32,
    #[serde(default)]
    socket: String,
    /// 应用没有运行时，由外部 MCP 的转发程序启动的。
    #[serde(default)]
    on_demand: bool,
}

/// 占着数据目录、可以请它退出的 Hub 的进程号：转发程序启动的，或者应用上一次运行时留下的。用户自己启动的不算。
/// 拿着监管的锁时才能问：应用记下的那个 Hub 也可能正由另一个 Amai 使用。
#[cfg(unix)]
pub(super) async fn retirable(layout: &HubLayout) -> Option<u32> {
    let running: RuntimeInfo = read_json(&layout.data_directory.join("host.json"))?;
    let left_by_us = fs::read_to_string(layout.pid_file()).is_ok_and(|id| id.trim().parse() == Ok(running.pid));
    if !running.on_demand && !left_by_us {
        return None;
    }
    // Hub 被强行结束时文件会留下，那个进程号之后可能给了别的进程。只认正在这个端点上监听的进程，由系统告诉我们是谁。
    let listener = tokio::net::UnixStream::connect(&running.socket).await.ok()?.peer_cred().ok()?.pid()?;
    (u32::try_from(listener) == Ok(running.pid)).then_some(running.pid)
}

/// 占着数据目录的 Hub 是转发程序启动的。应用自己启动的随应用退出，不会留下。
#[cfg(not(unix))]
pub(super) fn is_on_demand(layout: &HubLayout) -> bool {
    read_json(&layout.data_directory.join("host.json")).is_some_and(|running: RuntimeInfo| running.on_demand)
}

/// 正在写、不存在或者读不懂时都当作没有：下一次再看。
fn read_json<T: DeserializeOwned>(path: &Path) -> Option<T> {
    serde_json::from_slice(&fs::read(path).ok()?).ok()
}
