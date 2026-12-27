//! macOS：Homebrew 安装的副本由 Homebrew 升级（`amai_node_core::update::homebrew`），别的副本去下载页面。

use std::path::PathBuf;

use amai_node_core::instance::Instance;
use amai_node_core::update::homebrew::{Homebrew, UpgradeOutcome, UpgradeRecord};
use amai_node_core::update::{LATEST_RELEASE_API, ReleaseFeed};
use block2::RcBlock;
use bytes::Bytes;
use futures::future::BoxFuture;
use objc2_foundation::{
    NSData, NSError, NSHTTPURLResponse, NSMutableURLRequest, NSString, NSURL, NSURLResponse, NSURLSession,
    NSURLSessionConfiguration,
};
use tokio::sync::oneshot;

use super::{Installer, Launch, UpdateFailure};

pub(crate) struct SystemInstaller {
    /// 正在运行的应用包；不是应用包（直接运行的程序）时没有，也就不能升级。
    bundle: Option<PathBuf>,
    homebrew: Option<Homebrew>,
    record: UpgradeRecord,
    running_version: String,
}

impl SystemInstaller {
    pub fn new(instance: &Instance, running_version: &str) -> Self {
        let bundle = crate::macos::bundle_path();
        let homebrew = bundle.as_deref().and_then(|bundle| Homebrew::managing(bundle, &std::env::home_dir()?));
        Self {
            bundle,
            homebrew,
            record: UpgradeRecord::new(&std::env::temp_dir(), instance),
            running_version: running_version.to_owned(),
        }
    }
}

impl Installer for SystemInstaller {
    fn can_install(&self) -> bool {
        self.homebrew.is_some()
    }

    fn take_failure(&self) -> Option<UpdateFailure> {
        match self.record.take_outcome(&self.running_version)? {
            UpgradeOutcome::Succeeded => None,
            UpgradeOutcome::Failed { target, detail } => Some(UpdateFailure { version: target, detail }),
        }
    }

    fn prepare(&self, version: &str) -> BoxFuture<'_, Result<Launch, String>> {
        // 下载与校验由 Homebrew 在应用退出之后完成，这里只先记下来。
        let version = version.to_owned();
        Box::pin(async move {
            let (Some(homebrew), Some(bundle)) = (self.homebrew.clone(), self.bundle.clone()) else {
                return Err(String::new());
            };
            let record = self.record.clone();
            record.begin(&self.running_version, &version).map_err(|error| error.to_string())?;
            let launch = move || homebrew.launch(&record, &bundle).map_err(|error| error.to_string());
            Ok(Box::new(launch) as Launch)
        })
    }
}

impl ReleaseFeed for SystemInstaller {
    fn latest_release(&self) -> BoxFuture<'_, Option<Bytes>> {
        Box::pin(fetch(LATEST_RELEASE_API))
    }
}

/// 取回一个地址的内容；不是 200、超时或网络不通时为 `None`。
///
/// 用系统的 `URLSession`：代理设置、企业证书都照系统的来，也不必为一次请求带上另一套 HTTP 与 TLS 的实现。
async fn fetch(url: &str) -> Option<Bytes> {
    let body = request(url)?;
    body.await.ok()?
}

fn request(url: &str) -> Option<oneshot::Receiver<Option<Bytes>>> {
    const TIMEOUT: f64 = 15.0;
    let (reply, body) = oneshot::channel();
    let reply = std::sync::Mutex::new(Some(reply));
    let finished = RcBlock::new(move |data: *mut NSData, response: *mut NSURLResponse, _: *mut NSError| {
        // SAFETY: 系统给出的对象或空指针，在这次回调期间有效。
        let (data, response) = unsafe { (data.as_ref(), response.as_ref()) };
        let is_ok = response
            .and_then(|response| response.downcast_ref::<NSHTTPURLResponse>())
            .is_some_and(|response| response.statusCode() == 200);
        let body = data.filter(|_| is_ok).map(|data| Bytes::from(data.to_vec()));
        if let Some(reply) = reply.lock().unwrap().take() {
            let _ = reply.send(body);
        }
    });

    let url = NSURL::URLWithString(&NSString::from_str(url))?;
    let request = NSMutableURLRequest::requestWithURL(&url);
    request.setTimeoutInterval(TIMEOUT);
    request.setValue_forHTTPHeaderField(
        Some(&NSString::from_str("application/vnd.github+json")),
        &NSString::from_str("Accept"),
    );
    // 不留缓存与 Cookie。
    let configuration = NSURLSessionConfiguration::ephemeralSessionConfiguration();
    configuration.setTimeoutIntervalForResource(TIMEOUT);
    let session = NSURLSession::sessionWithConfiguration(&configuration);
    // SAFETY: 回调只用到自己拿到的参数与线程安全的通道，可以在任意线程上调用。
    unsafe { session.dataTaskWithRequest_completionHandler(&request, &finished) }.resume();
    session.finishTasksAndInvalidate();
    Some(body)
}

#[cfg(test)]
mod tests {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    use super::*;

    /// 本机的一个只答一次的 HTTP 服务。
    async fn serve_once(response: &'static str) -> (String, tokio::task::JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/latest", listener.local_addr().unwrap());
        let served = tokio::spawn(async move {
            let (mut connection, _) = listener.accept().await.unwrap();
            let mut request = vec![0; 4096];
            let length = connection.read(&mut request).await.unwrap();
            connection.write_all(response.as_bytes()).await.unwrap();
            connection.shutdown().await.unwrap();
            String::from_utf8_lossy(&request[..length]).into_owned()
        });
        (url, served)
    }

    #[tokio::test]
    async fn the_feed_reads_only_successful_answers() {
        let (url, served) = serve_once("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").await;
        assert_eq!(fetch(&url).await.as_deref(), Some(&b"{}"[..]));
        let request = served.await.unwrap();
        assert!(request.contains("Accept: application/vnd.github+json"), "{request}");

        let (url, _served) =
            serve_once("HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").await;
        assert_eq!(fetch(&url).await, None);
        // 没有人在听。
        assert_eq!(fetch("http://127.0.0.1:9/latest").await, None);
    }
}
