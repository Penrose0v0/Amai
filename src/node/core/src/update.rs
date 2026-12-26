//! 新版本检查。
//!
//! 只读取公开的版本号，不发送任何用户数据。发现新版本后由用户决定是否更新：macOS 上经 Homebrew（[`homebrew`]），
//! Windows 上由外壳的更新机制安装，其他情况打开下载页面。

#[cfg(target_os = "macos")]
pub mod homebrew;

use std::cmp::Ordering;
use std::time::Duration;

use bytes::Bytes;
use futures::future::BoxFuture;
use serde::Deserialize;
use tokio::sync::watch;

/// 最新正式版本（不含草稿与预发布）的接口。
pub const LATEST_RELEASE_API: &str = "https://api.github.com/repos/Penrose0v0/Amai/releases/latest";
pub const RELEASES_PAGE: &str = "https://github.com/Penrose0v0/Amai/releases/latest";

/// 去掉前导的 `v` 与空白。
pub fn normalize(version: &str) -> &str {
    let version = version.trim();
    version.strip_prefix(['v', 'V']).unwrap_or(version)
}

/// 逐段按数字比较：`0.10.0` 比 `0.9.9` 新，`0.1` 与 `0.1.0` 相同。不是数字的段按 0。
pub fn is_newer(candidate: &str, current: &str) -> bool {
    let segments = |version: &str| -> Vec<u64> {
        normalize(version).split('.').map(|segment| segment.parse().unwrap_or(0)).collect()
    };
    let (mut candidate, mut current) = (segments(candidate), segments(current));
    let length = candidate.len().max(current.len());
    candidate.resize(length, 0);
    current.resize(length, 0);
    candidate.cmp(&current) == Ordering::Greater
}

/// 从接口的响应里取出版本号。草稿、预发布或格式不对时为 `None`。
pub fn latest_version(release: &[u8]) -> Option<String> {
    #[derive(Deserialize)]
    struct Release {
        tag_name: String,
        #[serde(default)]
        draft: bool,
        #[serde(default)]
        prerelease: bool,
    }
    let release: Release = serde_json::from_slice(release).ok()?;
    let version = normalize(&release.tag_name);
    let is_numeric = version.split('.').all(|segment| segment.parse::<u64>().is_ok());
    (!release.draft && !release.prerelease && is_numeric).then(|| version.to_owned())
}

/// 取回 [`LATEST_RELEASE_API`] 的响应。由外壳实现：要遵守系统的代理设置与证书信任。
pub trait ReleaseFeed: Send + Sync {
    /// 响应不是 200、超时（15 秒左右）或网络不通时为 `None`：下次再查。
    fn latest_release(&self) -> BoxFuture<'_, Option<Bytes>>;
}

/// 定时检查。结果经 [`Self::available`] 发布。
pub struct UpdateChecker {
    running_version: String,
    available: watch::Sender<Option<String>>,
}

impl UpdateChecker {
    /// 避开启动时的忙碌。
    const FIRST_CHECK: Duration = Duration::from_secs(15);
    const INTERVAL: Duration = Duration::from_secs(6 * 3600);

    pub fn new(running_version: impl Into<String>) -> Self {
        Self { running_version: running_version.into(), available: watch::Sender::new(None) }
    }

    /// 比正在运行的更新的版本号；没有、还没查过时为 `None`。
    pub fn available(&self) -> watch::Receiver<Option<String>> {
        self.available.subscribe()
    }

    /// 一直运行，直到被取消。
    pub async fn run(&self, feed: &dyn ReleaseFeed) {
        tokio::time::sleep(Self::FIRST_CHECK).await;
        loop {
            self.check(feed).await;
            tokio::time::sleep(Self::INTERVAL).await;
        }
    }

    /// 查一次。没有得到有效的答复时保留上一次的结果。
    pub async fn check(&self, feed: &dyn ReleaseFeed) {
        let release = feed.latest_release().await;
        let Some(latest) = release.as_deref().and_then(latest_version) else {
            tracing::info!("update check skipped");
            return;
        };
        let newer = is_newer(&latest, &self.running_version).then_some(latest);
        self.available.send_if_modified(|available| {
            let changed = *available != newer;
            *available = newer;
            changed
        });
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;

    #[test]
    fn versions_compare_numerically() {
        assert_eq!(normalize(" v0.2.0 "), "0.2.0");
        for (candidate, current, newer) in [
            ("0.2.0", "0.1.0", true),
            ("v0.10.0", "0.9.9", true),
            ("1.0", "0.9.9", true),
            ("0.1.0", "0.1.0", false),
            ("0.1", "0.1.0", false),
            ("0.1.0", "0.2.0", false),
        ] {
            assert_eq!(is_newer(candidate, current), newer, "{candidate} {current}");
        }
    }

    #[test]
    fn only_published_releases_with_a_numeric_tag_count() {
        let parse = |text: &str| latest_version(text.as_bytes());
        assert_eq!(parse(r#"{"tag_name":"v0.2.0","draft":false,"prerelease":false}"#).as_deref(), Some("0.2.0"));
        assert_eq!(parse(r#"{"tag_name":"0.3.1"}"#).as_deref(), Some("0.3.1"));
        for ignored in [
            r#"{"tag_name":"v0.2.0","prerelease":true}"#,
            r#"{"tag_name":"v0.2.0","draft":true}"#,
            r#"{"tag_name":"nightly"}"#,
            r#"{"tag_name":""}"#,
            r#"{"message":"API rate limit exceeded"}"#,
            "not json",
        ] {
            assert_eq!(parse(ignored), None, "{ignored}");
        }
    }

    struct Answers(Mutex<Vec<Option<&'static str>>>);

    impl ReleaseFeed for Answers {
        fn latest_release(&self) -> BoxFuture<'_, Option<Bytes>> {
            let next = self.0.lock().unwrap().pop().flatten();
            Box::pin(async move { next.map(|text| Bytes::from_static(text.as_bytes())) })
        }
    }

    #[tokio::test(start_paused = true)]
    async fn checks_shortly_after_launch_and_then_a_few_times_a_day() {
        let checker = UpdateChecker::new("0.5.0");
        let mut available = checker.available();
        // 从后往前取：有新版本、没有答复、撤回。
        let feed = Answers(Mutex::new(vec![Some(r#"{"tag_name":"v0.5.0"}"#), None, Some(r#"{"tag_name":"v0.6.0"}"#)]));
        let started = tokio::time::Instant::now();
        tokio::select! {
            () = checker.run(&feed) => unreachable!(),
            () = async {
                available.changed().await.unwrap();
                assert_eq!(available.borrow_and_update().as_deref(), Some("0.6.0"));
                assert_eq!(started.elapsed(), Duration::from_secs(15));
                available.changed().await.unwrap();
                assert_eq!(*available.borrow_and_update(), None);
                // 中间没有答复的那次不改变结果。
                assert_eq!(started.elapsed(), Duration::from_secs(15 + 12 * 3600));
            } => {}
        }
    }
}
