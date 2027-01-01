//! 发布之前从外面检查一份真的安装（`scripts/node/verify-instance.mjs`）。
//!
//! 只对测试实例（`test-…`）有效，并且它的数据目录里要有 `verify` 目录；正式与开发的安装里走不到这里。macOS 上实例由包里签过名的
//! Info.plist 决定，所以检查的就是要发布的那个程序，只换了身份。
//!
//! 一次一件事：对方把 `request.json` 改名放进这个目录，这里做完，把 `reply.json` 改名放进去。页面能做的调用原样交给核心，这里
//! 没有自己的业务。检查时屏幕是看不见的（[`without_screen`]）：它不该碰到用户正在看的内容，而 Windows 上没有系统的授权挡着。

#[cfg(target_os = "macos")]
#[path = "verify/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "verify/windows.rs"]
mod system;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::node as pb;
use amai_node_core::capture::{AxCapture, AxUnavailable};
use amai_node_core::config::ExclusionConfiguration;
use amai_node_core::image::PixelImage;
use amai_node_core::instance::{Instance, Os};
use amai_node_core::perception::privacy::ExclusionRules;
use amai_node_core::perception::windows::WindowDecision;
use amai_node_core::platform::{
    AccessibilityReader, AxReadLimits, AxTarget, ControlSources, FocusReading, FrontmostApp, Platform, ScreenCapture,
    ScreenCaptureError, ScreenCaptureRequest, ScreenSource, SelectionSource, WindowListError, WindowListSnapshot,
    WindowListSource,
};
use amai_node_core::service::{Body, BoxError, is_streaming};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use http_body_util::BodyExt;
use serde::Deserialize;
use serde_json::{Value, json};
use tauri::webview::PlatformWebview;
use tauri::{AppHandle, Manager, WebviewWindow};
use tokio::sync::oneshot;

use crate::app::{Parts, open_main};
use crate::bridge::Page;
use crate::lifecycle;
use crate::node::Node;

const REQUEST: &str = "request.json";
const REPLY: &str = "reply.json";
/// 多久看一次有没有新的请求。
const PACE: Duration = Duration::from_millis(100);
/// 页面多久不回答算没有回答。
const PAGE_LIMIT: Duration = Duration::from_secs(5);

/// 有人要检查这个实例。
pub struct Verification {
    directory: PathBuf,
    /// 这个应用的窗口在系统的窗口清单里带着的标识。
    own_app_id: String,
}

impl Verification {
    pub fn requested(instance: &Instance, state_directory: &Path) -> Option<Self> {
        let directory = state_directory.join("verify");
        let own_app_id = amai_node_platform::own_app_id(instance);
        (instance.id().starts_with("test-") && directory.is_dir()).then_some(Self { directory, own_app_id })
    }

    /// 没有人来操作系统的对话框：要选文件夹时，选中的总是这一个（还没有时算取消）。
    pub(crate) fn chosen_folder(&self) -> PathBuf {
        self.directory.join("folder")
    }

    /// 一直回答，直到应用退出。
    pub(crate) async fn serve(self, app: AppHandle, node: Arc<dyn Node>) {
        tracing::info!("this instance is being verified; the screen stays unseen");
        loop {
            tokio::time::sleep(PACE).await;
            let path = self.directory.join(REQUEST);
            let Ok(text) = tokio::fs::read(&path).await else { continue };
            if let Err(error) = tokio::fs::remove_file(&path).await {
                tracing::warn!(%error, "a verification request could not be taken");
                continue;
            }
            let (id, result) = match serde_json::from_slice::<Request>(&text) {
                Ok(request) => (request.id, self.act(&app, &*node, request.action).await),
                Err(error) => (0, Err(error.to_string())),
            };
            let reply = match result {
                Ok(value) => json!({ "id": id, "result": value }),
                Err(error) => json!({ "id": id, "error": error }),
            };
            if let Err(error) = self.put(REPLY, reply.to_string().as_bytes()).await {
                tracing::warn!(%error, "a verification reply could not be written");
            }
        }
    }

    async fn act(&self, app: &AppHandle, node: &dyn Node, action: Action) -> Result<Value, String> {
        match action {
            Action::Call { path, headers, body } => return call(node, &path, headers, &body).await,
            Action::Look { pictures } => return Ok(self.look(app, pictures).await),
            Action::Open(page) => match Page::from_label(&page) {
                Some(Page::Main) => open_main(app),
                Some(Page::Settings) => node.show_settings(pb::SettingsPage::General),
                Some(Page::Assistant) => app.state::<Parts>().panel.toggle(app),
                Some(page) => app.state::<Parts>().pages.open(app, page),
                None => return Err(format!("no such page: {page}")),
            },
            Action::Close(page) => {
                let page = Page::from_label(&page).ok_or_else(|| format!("no such page: {page}"))?;
                app.state::<Parts>().pages.close(app, page);
            }
            Action::Press { page, what } => {
                let window = app.get_webview_window(&page).ok_or_else(|| format!("{page} is not open"))?;
                press(&window, &what).await?;
            }
            // 写完回答还要一点时间，退出前的收尾比它长得多。
            Action::Quit => lifecycle::quit(app),
        }
        Ok(Value::Null)
    }

    /// 现在有哪些窗口，页面起来没有。只有大小与文字的长度，没有内容；要看样子时另存成图片，并给出没有显示全的文字。
    async fn look(&self, app: &AppHandle, pictures: bool) -> Value {
        let mut windows = Vec::new();
        for page in Page::ALL {
            let Some(window) = app.get_webview_window(page.label()) else { continue };
            let is_visible = with_webview(&window, |webview, reply| reply.send(system::is_visible(webview))).await;
            let mut seen = json!({
                "page": page.label(), "visible": is_visible.unwrap_or(false), "content": ask(&window, CONTENT).await,
            });
            if pictures {
                ask(&window, SETTLE).await;
                seen["cut"] = ask(&window, CUT).await;
                if let Some(picture) = picture(&window).await {
                    let file = format!("{}.png", page.label());
                    match self.put(&file, &picture).await {
                        Ok(()) => seen["picture"] = file.into(),
                        Err(error) => tracing::warn!(%error, "a picture could not be saved"),
                    }
                }
            }
            windows.push(seen);
        }
        json!({ "pid": std::process::id(), "windows": windows, "own": self.own_windows() })
    }

    /// 系统的窗口清单里有几个窗口是自己的，其中几个照正式的规则不会被采集。清单里别人的窗口当场丢掉，什么也不留。
    fn own_windows(&self) -> Value {
        let rules = ExclusionRules::configured(&ExclusionConfiguration::default_for(Os::CURRENT), [&self.own_app_id]);
        let Some(list) = system::windows() else { return Value::Null };
        let own: Vec<_> = list.iter().filter(|window| window.pid == std::process::id()).collect();
        let excluded = own.iter().filter(|window| rules.windows.decide(window) != WindowDecision::Allowed).count();
        json!({ "listed": own.len(), "excluded": excluded })
    }

    /// 写好再改名：对方看到文件时，内容已经完整。
    async fn put(&self, name: &str, content: &[u8]) -> std::io::Result<()> {
        let unfinished = self.directory.join(format!("{name}.new"));
        tokio::fs::write(&unfinished, content).await?;
        tokio::fs::rename(&unfinished, self.directory.join(name)).await
    }
}

#[derive(Debug, Deserialize)]
struct Request {
    id: u64,
    #[serde(flatten)]
    action: Action,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Action {
    /// 与页面的调用相同。请求体与响应体是 base64。
    Call {
        path: String,
        headers: BTreeMap<String, String>,
        body: String,
    },
    Look {
        #[serde(default)]
        pictures: bool,
    },
    /// 页面的名字；`assistant` 与按一次快捷键相同。
    Open(String),
    Close(String),
    /// 点一下页面里的一处；`what` 是 CSS 选择器。
    Press {
        page: String,
        what: String,
    },
    Quit,
}

async fn call(node: &dyn Node, path: &str, headers: BTreeMap<String, String>, body: &str) -> Result<Value, String> {
    let mut request = http::Request::post(path);
    for (name, value) in headers {
        request = request.header(name, value);
    }
    let body = BASE64.decode(body).map_err(|error| error.to_string())?;
    let request = request.body(Bytes::from(body)).map_err(|error| error.to_string())?;
    let is_stream = is_streaming(request.headers());
    let (head, body) = node.api().call(request).await.into_parts();
    let body =
        if is_stream { first_message(body).await } else { body.collect().await.map(|body| body.to_bytes().into()) };
    let body = body.map_err(|_| "the response broke off")?;
    let headers: BTreeMap<&str, &str> =
        head.headers.iter().filter_map(|(name, value)| Some((name.as_str(), value.to_str().ok()?))).collect();
    Ok(json!({ "status": head.status.as_u16(), "headers": headers, "body": BASE64.encode(body) }))
}

/// 流式调用只取第一条消息：各个 `Watch…` 一开始就给出现在的值。放开响应体，调用随之取消。
async fn first_message(mut body: Body) -> Result<Vec<u8>, BoxError> {
    let mut received = Vec::new();
    while let Some(frame) = body.frame().await {
        if let Ok(data) = frame?.into_data() {
            received.extend_from_slice(&data);
        }
        // 一个字节的标志，四个字节的长度，然后是内容。
        if let Some(&[_, a, b, c, d]) = received.first_chunk::<5>()
            && received.len() >= 5 + u32::from_be_bytes([a, b, c, d]) as usize
        {
            break;
        }
    }
    Ok(received)
}

/// 加载完没有、多大、用的什么语言、有多少文字、有没有报错的地方。
const CONTENT: &str = "({ ready: document.readyState, size: [innerWidth, innerHeight],
    language: document.documentElement.lang, text: document.body.innerText.trim().length,
    alerts: document.querySelectorAll('[role=alert]').length })";

/// 过渡直接走到结尾：看不见的窗口里（锁着屏、被盖住），动画是停着的。没有尽头的那些照旧。
const SETTLE: &str = "document.getAnimations().forEach((it) => { try { it.finish() } catch {} })";

/// 比放它的地方大的文字：被截断，或者伸到了外面。能滚动着看全的、只给读屏软件的（一个像素大）不算。
const CUT: &str = "(() => {
    const boxes = new Set(), texts = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT)
    while (texts.nextNode()) {
        let box = texts.currentNode.parentElement
        // 行内的元素没有自己的大小。
        while (box && box.clientWidth === 0) box = box.parentElement
        if (texts.currentNode.data.trim() && box?.clientWidth > 1 && box.checkVisibility({ visibilityProperty: true })) boxes.add(box)
    }
    return [...boxes].filter((box) => {
        const { overflowX, overflowY } = getComputedStyle(box)
        const isCut = /hidden|clip/.test(overflowY) && box.scrollHeight > box.clientHeight + 4
        return isCut || (!/auto|scroll/.test(overflowX) && box.scrollWidth > box.clientWidth + 1)
    }).map((box) => box.innerText.trim().slice(0, 100))
})()";

/// 在页面里求一个表达式的值；页面没有回答时为空。
async fn ask(window: &WebviewWindow, what: &str) -> Value {
    let what = format!("JSON.stringify({what})");
    let answer = answered(|reply| window.eval_with_callback(what, move |json| reply.send(json))).await;
    // 网页视图把结果再写成一遍 JSON。
    let text: Option<String> = answer.and_then(|json| serde_json::from_str(&json).ok());
    text.and_then(|text| serde_json::from_str(&text).ok()).unwrap_or_default()
}

async fn press(window: &WebviewWindow, what: &str) -> Result<(), String> {
    let selector = Value::from(what);
    let click =
        format!("(() => {{ const it = document.querySelector({selector}); it?.click(); return Boolean(it) }})()");
    if ask(window, &click).await == true { Ok(()) } else { Err(format!("nothing to press: {what}")) }
}

/// 页面画出来的样子（PNG）。由网页视图自己给出，不经过屏幕，锁着屏也能用。
async fn picture(window: &WebviewWindow) -> Option<Vec<u8>> {
    with_webview(window, |webview, reply| system::picture(webview, move |png| reply.send(png))).await?
}

/// 只有第一次有用的回答。
struct Reply<T>(Mutex<Option<oneshot::Sender<T>>>);

impl<T> Reply<T> {
    fn send(&self, value: T) {
        if let Some(reply) = self.0.lock().unwrap().take() {
            let _ = reply.send(value);
        }
    }
}

/// 在主线程上使用网页视图。
async fn with_webview<T: Send + 'static>(
    window: &WebviewWindow,
    ask: impl FnOnce(&PlatformWebview, Reply<T>) + Send + 'static,
) -> Option<T> {
    answered(|reply| window.with_webview(move |webview| ask(&webview, reply))).await
}

async fn answered<T>(ask: impl FnOnce(Reply<T>) -> tauri::Result<()>) -> Option<T> {
    let (reply, answer) = oneshot::channel();
    ask(Reply(Mutex::new(Some(reply)))).ok()?;
    tokio::time::timeout(PAGE_LIMIT, answer).await.ok()?.ok()
}

/// 读屏幕上内容的几个来源换成什么也读不到的，其余照旧。
pub fn without_screen(platform: Platform) -> Platform {
    let unseen = Arc::new(Unseen);
    // 看不到屏幕，也就不该按它来操作。运行命令不靠屏幕，留着真的。
    let control = ControlSources { commands: platform.control.commands, ..amai_node_core::control::inert() };
    Platform {
        screen: unseen.clone(),
        windows: unseen.clone(),
        accessibility: unseen.clone(),
        selection: unseen,
        control,
        ..platform
    }
}

struct Unseen;

impl ScreenSource for Unseen {
    fn capture_displays(&self, _: ScreenCaptureRequest) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>> {
        async { Err(ScreenCaptureError::PermissionDenied) }.boxed()
    }

    fn capture_window(&self, _: u32, _: u32) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>> {
        async { Err(ScreenCaptureError::PermissionDenied) }.boxed()
    }
}

impl WindowListSource for Unseen {
    fn snapshot(&self) -> Result<WindowListSnapshot, WindowListError> {
        Err(WindowListError::Unavailable)
    }
}

impl AccessibilityReader for Unseen {
    fn read(&self, _: &AxTarget, _: &AxReadLimits) -> AxCapture {
        Err(AxUnavailable::NotTrusted)
    }
}

impl SelectionSource for Unseen {
    fn read(&self, _: &FrontmostApp, _: bool) -> FocusReading {
        FocusReading::default()
    }
}

#[cfg(test)]
mod tests {
    use buffa::Message;
    use futures::{StreamExt, stream};
    use http_body::Frame;
    use http_body_util::StreamBody;

    use super::*;
    use crate::demo::fake::{Behavior, FakeNode, no_handles};

    #[test]
    fn only_a_test_instance_that_was_asked_can_be_verified() {
        let directory = tempfile::tempdir().unwrap();
        let test = Instance::test("release").unwrap();
        assert!(Verification::requested(&test, directory.path()).is_none());
        std::fs::create_dir(directory.path().join("verify")).unwrap();
        assert!(Verification::requested(&test, directory.path()).is_some());
        assert!(Verification::requested(&Instance::dev(), directory.path()).is_none());
        assert!(Verification::requested(&Instance::official(), directory.path()).is_none());
    }

    #[test]
    fn requests_are_read_as_the_script_writes_them() {
        let action = |text: &str| serde_json::from_str::<Request>(text).map(|request| (request.id, request.action));
        assert!(matches!(action(r#"{"id":1,"look":{}}"#).unwrap(), (1, Action::Look { pictures: false })));
        assert!(
            matches!(action(r#"{"id":2,"open":"settings"}"#).unwrap(), (2, Action::Open(page)) if page == "settings")
        );
        assert!(matches!(action(r#"{"id":3,"quit":null}"#).unwrap(), (3, Action::Quit)));
        let press = action(r##"{"id":4,"press":{"page":"main","what":"#a"}}"##).unwrap();
        assert!(matches!(press, (4, Action::Press { page, what }) if page == "main" && what == "#a"));
        assert!(action(r#"{"id":5,"erase":{}}"#).is_err());
    }

    #[tokio::test]
    async fn a_call_gets_the_same_answer_a_page_gets() {
        let node = FakeNode::new(no_handles(), Behavior::default());
        let request = BASE64.encode(pb::GetStatusRequest::default().encode_to_vec());
        let headers = BTreeMap::from([("content-type".to_owned(), "application/proto".to_owned())]);
        let answer = call(&node, "/amai.node.v1.NodeService/GetStatus", headers.clone(), &request).await.unwrap();
        assert_eq!(answer["status"], 200);
        let body = BASE64.decode(answer["body"].as_str().unwrap()).unwrap();
        assert!(pb::GetStatusResponse::decode_from_slice(&body).unwrap().status.is_set());

        let refused = call(&node, "/amai.node.v1.NodeService/NoSuchMethod", headers, &request).await.unwrap();
        assert_ne!(refused["status"], 200);
        assert!(call(&node, "/x", BTreeMap::new(), "not base64!").await.is_err());
    }

    #[tokio::test]
    async fn a_stream_is_let_go_after_its_first_message() {
        // 一条消息分两块到达，后面的那条永远不来。
        let chunks =
            [&[0, 0, 0, 0, 3, 7][..], &[8, 9, 0, 0]].map(|chunk| Ok(Frame::data(Bytes::copy_from_slice(chunk))));
        let endless = stream::iter(chunks).chain(stream::pending());
        let received = first_message(StreamBody::new(endless).boxed_unsync()).await.unwrap();
        assert_eq!(received, [0, 0, 0, 0, 3, 7, 8, 9, 0, 0]);
    }
}
