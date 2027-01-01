//! 页面的窗口：需要时创建，关闭就连同网页视图一起销毁——一个网页视图常驻要占几十 MB。
//!
//! 助手面板也在这里创建与销毁，什么时候显示由 [`crate::panel`] 决定。

#[cfg(target_os = "macos")]
#[path = "pages/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "pages/windows.rs"]
mod system;

#[cfg(all(feature = "demo", target_os = "macos"))]
pub(crate) use system::FRAME_NAME;

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use tauri::webview::{NewWindowResponse, PageLoadEvent, PermissionResponse};
use tauri::{AppHandle, Manager, Url, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent, Wry};

use crate::app::Parts;
use crate::bridge::{Calls, Page};
use crate::dialogs;
use crate::panics::finished;
use crate::strings::Strings;

/// 页面迟迟没有加载好时也先把窗口显示出来，不能让点击没有反应。
const SHOW_ANYWAY: Duration = Duration::from_millis(1500);
/// Windows 的字体更高，按钮上的字更长：权限那一步放不进 macOS 的高度，会出现滚动条。
const ONBOARDING_HEIGHT: f64 = if cfg!(windows) { 610.0 } else { 560.0 };
/// 销毁一个窗口至多等多久。
const DESTROY_LIMIT: Duration = Duration::from_secs(2);

pub(crate) struct Pages {
    calls: Calls,
    /// 应用的名字，主窗口的标题。
    name: String,
    /// 网页视图自己的数据（界面记住的宽度之类）放在哪里。macOS 由系统按包标识安排，不用给。
    state_directory: PathBuf,
    /// 打开网页的调试工具。
    allows_inspection: bool,
    /// 创建窗口要等网页视图起来，不能在主线程上等；一次只创建一个，连着点两下不会得到两个。
    opening: Mutex<()>,
    unseen: Mutex<Unseen>,
    /// 用户关掉了、只是藏着的：页面还在等一件事的结果（见 [`Pages::put_away`]）。
    put_away: Mutex<HashSet<Page>>,
    crashes: Mutex<HashMap<Page, Crashes>>,
}

/// 窗口的样子。
struct Look<'a> {
    title: &'a str,
    size: (f64, f64),
    /// 能调整大小的最小尺寸；没有时大小固定。
    minimum: Option<(f64, f64)>,
}

impl Pages {
    pub fn new(calls: Calls, name: String, state_directory: PathBuf, allows_inspection: bool) -> Self {
        Self {
            calls,
            name,
            state_directory,
            allows_inspection,
            opening: Mutex::default(),
            unseen: Mutex::default(),
            put_away: Mutex::default(),
            crashes: Mutex::default(),
        }
    }

    fn look<'a>(&'a self, page: Page, strings: &'a Strings) -> Look<'a> {
        let fixed = |title, size| Look { title, size, minimum: None };
        match page {
            Page::Main => Look { title: &self.name, size: (1100.0, 720.0), minimum: Some((760.0, 520.0)) },
            Page::Settings => fixed(&strings.window_settings, (620.0, 560.0)),
            Page::Onboarding => fixed(&strings.window_onboarding, (600.0, ONBOARDING_HEIGHT)),
            Page::Pairing => fixed(&self.name, (380.0, 270.0)),
            Page::Assistant => Look { title: &self.name, size: (460.0, 580.0), minimum: Some((380.0, 400.0)) },
        }
    }

    /// 打开并带到最前；已经打开的只带到最前。立即返回。
    pub fn open(&self, app: &AppHandle, page: Page) {
        let app = app.clone();
        tauri::async_runtime::spawn_blocking(move || {
            let parts = app.state::<Parts>();
            match parts.pages.obtain(&app, page) {
                // 还没有加载好的，加载好之后自己会显示。
                Ok(window) if !parts.pages.unseen.lock().unwrap().contains(page) => show(&window, page),
                Ok(_) => {}
                Err(error) => {
                    tracing::error!(page = page.label(), %error, "a window could not be opened");
                    report_failure(parts.strings());
                }
            }
        });
    }

    /// 准备好一个页面，不显示。返回它可不可以用。
    pub async fn prepare(&self, app: &AppHandle, page: Page) -> bool {
        let app = app.clone();
        let prepared = tauri::async_runtime::spawn_blocking(move || {
            let window = app.state::<Parts>().pages.obtain(&app, page);
            window.map(|_| ()).inspect_err(|error| {
                tracing::error!(page = page.label(), %error, "a page could not be prepared");
            })
        });
        matches!(finished("prepare a page", prepared).await, Some(Ok(())))
    }

    /// 已经有的窗口，没有时创建一个。会等主线程，只在后台线程上调用。
    fn obtain(&self, app: &AppHandle, page: Page) -> tauri::Result<WebviewWindow> {
        let _opening = self.opening.lock().unwrap();
        self.put_away.lock().unwrap().remove(&page);
        match app.get_webview_window(page.label()) {
            Some(window) => Ok(window),
            None => self.create(app, page),
        }
    }

    pub fn close(&self, app: &AppHandle, page: Page) {
        if let Some(window) = app.get_webview_window(page.label())
            && let Err(error) = window.close()
        {
            tracing::warn!(page = page.label(), %error, "a window could not be closed");
        }
    }

    /// 销毁一个页面，不问它的意思。`is_unwanted` 在没有别人能创建或取用窗口的时候调用；返回之后再要这个页面，得到的是新的。
    pub async fn discard(
        &self,
        app: &AppHandle,
        page: Page,
        is_unwanted: impl FnOnce(&Parts) -> bool + Send + 'static,
    ) {
        let app = app.clone();
        let discarded = tauri::async_runtime::spawn_blocking(move || {
            let parts = app.state::<Parts>();
            let _opening = parts.pages.opening.lock().unwrap();
            let Some(window) = app.get_webview_window(page.label()).filter(|_| is_unwanted(&parts)) else { return };
            if let Err(error) = window.destroy() {
                tracing::warn!(page = page.label(), %error, "a page could not be destroyed");
                return;
            }
            let deadline = Instant::now() + DESTROY_LIMIT;
            while app.get_webview_window(page.label()).is_some() && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(10));
            }
        });
        finished("discard a page", discarded).await;
    }

    /// 界面语言变了：窗口的标题跟着变，页面里的文字由页面自己换。在主线程上调用。
    pub fn retitle(&self, app: &AppHandle, strings: &Strings) {
        for page in Page::ALL {
            if let Some(window) = app.get_webview_window(page.label())
                && let Err(error) = system::retitle(&window, page, self.look(page, strings).title)
            {
                tracing::warn!(page = page.label(), %error, "a window could not be renamed");
            }
        }
    }

    /// 页面加载好了，返回该不该显示它的窗口。重新加载的不用：窗口早就在了，或者用户已经切到别处。
    pub fn is_first_load(&self, page: Page) -> bool {
        self.unseen.lock().unwrap().loaded(page)
    }

    /// 窗口已经销毁，或者页面重新加载、进程没有了：调用的结果没有人收。
    pub fn page_gone(&self, page: Page) {
        self.calls.page_gone(page);
    }

    /// 用户关掉了窗口，页面却还在等结果：识别人物、登录这些要几分钟甚至更久。先藏起来，等到了再销毁；期间再打开，看到的还是
    /// 原来的页面与它的进度。
    fn put_away(&self, window: &WebviewWindow, page: Page) {
        self.put_away.lock().unwrap().insert(page);
        if let Err(error) = window.hide() {
            tracing::warn!(page = page.label(), %error, "a window could not be hidden");
        }
        let app = window.app_handle().clone();
        tauri::async_runtime::spawn(async move {
            let pages = &app.state::<Parts>().pages;
            pages.calls.answered(page).await;
            pages.discard(&app, page, move |parts| parts.pages.put_away.lock().unwrap().remove(&page)).await;
        });
    }

    fn create(&self, app: &AppHandle, page: Page) -> tauri::Result<WebviewWindow> {
        let parts = app.state::<Parts>();
        let look = self.look(page, parts.strings());
        let request = (page == Page::Pairing).then(|| parts.asked_request()).flatten();
        let mut builder = self
            .webview(app, page, request.as_deref())
            .title(look.title)
            .inner_size(look.size.0, look.size.1)
            .resizable(look.minimum.is_some())
            .maximizable(look.minimum.is_some())
            .center()
            // 加载好再显示，不闪一下空白。
            .visible(false)
            .focused(false);
        if let Some((width, height)) = look.minimum {
            builder = builder.min_inner_size(width, height);
        }
        // 拖文件进面板由页面自己处理。别的页面不收文件，留着 Tauri 的处理：它不会让网页视图去打开拖进来的文件。
        if page == Page::Assistant {
            builder = builder.disable_drag_drop_handler();
        }
        // 面板什么时候显示由面板决定。
        let unseen = (page != Page::Assistant).then(|| self.unseen.lock().unwrap().add(page));
        let window = system::decorate(builder, app, page).build()?;

        let events = window.clone();
        let created = Created { page, unseen, request };
        window.on_window_event(move |event| on_window_event(&events, &created, event));
        system::prepare(&window, page, &self.state_directory)?;
        if let Some(unseen) = unseen {
            let late = window.clone();
            tauri::async_runtime::spawn(async move {
                tokio::time::sleep(SHOW_ANYWAY).await;
                if late.state::<Parts>().pages.unseen.lock().unwrap().forget(page, unseen) {
                    tracing::warn!(page = page.label(), "a page took too long to load");
                    show(&late, page);
                }
            });
        }
        Ok(window)
    }

    /// 显示某个页面的网页视图，还没有决定窗口的样子。
    ///
    /// 页面只有应用自己打包的内容：不去别的地址，不开新窗口，不下载，不要任何浏览器的权限。
    fn webview<'a>(
        &self,
        app: &'a AppHandle,
        page: Page,
        request: Option<&str>,
    ) -> WebviewWindowBuilder<'a, Wry, AppHandle> {
        let mut builder = WebviewWindowBuilder::new(app, page.label(), WebviewUrl::App(address(page, request).into()))
            .on_navigation(is_page)
            .on_new_window(|_, _| NewWindowResponse::Deny)
            .on_download(|_, _| false)
            .on_permission_request(|_, _| PermissionResponse::Deny)
            .on_page_load(move |window, load| {
                let parts = window.state::<Parts>();
                match load.event() {
                    // 重新加载：原来的页面不在了。
                    PageLoadEvent::Started => parts.pages.page_gone(page),
                    PageLoadEvent::Finished => parts.page_loaded(&window, page),
                }
            })
            .devtools(self.allows_inspection)
            .zoom_hotkeys_enabled(false)
            .general_autofill_enabled(false);
        if !self.allows_inspection {
            builder = builder.initialization_script(include_str!("scripts/context_menu.js"));
        }
        system::configure(builder, app, &self.state_directory)
    }

    /// 网页的进程崩溃了。返回该不该重新加载：反复崩溃时不再试，留着只会一直占用处理器。
    pub fn should_reload(&self, page: Page) -> bool {
        self.crashes.lock().unwrap().entry(page).or_default().record(Instant::now())
    }
}

/// 一个窗口创建时就定下来的事。
struct Created {
    page: Page,
    /// 在 [`Unseen`] 里的编号。面板没有。
    unseen: Option<u64>,
    /// 配对确认问的是哪一个请求。
    request: Option<String>,
}

fn on_window_event(window: &WebviewWindow, created: &Created, event: &WindowEvent) {
    let page = created.page;
    let app = window.app_handle();
    let parts = window.state::<Parts>();
    match event {
        // 面板的窗口留着，下次马上能用。
        WindowEvent::CloseRequested { api, .. } if page == Page::Assistant => {
            api.prevent_close();
            parts.panel.close(app);
        }
        WindowEvent::CloseRequested { api, .. } if page != Page::Pairing && parts.pages.calls.is_waiting(page) => {
            api.prevent_close();
            parts.pages.put_away(window, page);
        }
        // 从面板到了应用的另一个窗口，又从那里离开了应用：面板也该收起。
        WindowEvent::Focused(false) => parts.panel.lost_focus(app),
        WindowEvent::Destroyed => {
            if let Some(unseen) = created.unseen {
                parts.pages.unseen.lock().unwrap().forget(page, unseen);
            }
            parts.pages.page_gone(page);
            system::closed(page);
            parts.page_closed(app, page, created.request.as_deref());
        }
        _ => {}
    }
}

/// 窗口建不出来。没有窗口可以说明原因，只能用系统的对话框。
pub(crate) fn report_failure(strings: &Strings) {
    dialogs::report(&strings.window_failed, &strings.window_failed_detail);
}

/// 显示窗口并带到最前。
pub(crate) fn show(window: &WebviewWindow, page: Page) {
    if let Err(error) = system::reveal(window, page) {
        tracing::warn!(page = page.label(), %error, "a window could not be shown");
    }
}

/// 带到最前并切换到应用：菜单栏（托盘）应用不会因为窗口出现就自己到前面来。
fn bring_to_front(window: &WebviewWindow) -> tauri::Result<()> {
    if window.is_minimized()? {
        window.unminimize()?;
    }
    window.show()?;
    window.set_focus()
}

/// 应用要退出了，先从眼前消失。在主线程上调用。
pub(crate) fn hide_all(app: &AppHandle) {
    system::hide(app.webview_windows().into_values());
}

/// 页面在应用里的地址。`request` 是配对确认问的那一个请求。
fn address(page: Page, request: Option<&str>) -> String {
    let file = if page == Page::Main { "index.html".to_owned() } else { format!("{}.html", page.label()) };
    let Some(request) = request else { return file };
    let with_query = Url::parse_with_params("http://localhost", [("request", request)]).expect("the base is valid");
    format!("{file}?{}", with_query.query().unwrap_or_default())
}

/// 应用自己打包的页面。
fn is_page(url: &Url) -> bool {
    let (scheme, host) = if cfg!(windows) { ("http", "tauri.localhost") } else { ("tauri", "localhost") };
    url.scheme() == scheme && url.host_str() == Some(host)
}

/// 已经创建、还没有加载好的窗口，加载好之后才显示。
///
/// 一个页面的窗口关掉之后可以马上再打开，所以每个窗口有自己的编号：前一个留下的计时与事件不能算到后一个头上，否则它永远不会显示。
#[derive(Default)]
struct Unseen {
    last: u64,
    windows: HashMap<Page, u64>,
}

impl Unseen {
    fn add(&mut self, page: Page) -> u64 {
        self.last += 1;
        self.windows.insert(page, self.last);
        self.last
    }

    fn contains(&self, page: Page) -> bool {
        self.windows.contains_key(&page)
    }

    /// 页面加载好了。返回它的窗口是不是还没有显示过。
    fn loaded(&mut self, page: Page) -> bool {
        self.windows.remove(&page).is_some()
    }

    /// 不再等这一个窗口。返回它是不是还没有显示过。
    fn forget(&mut self, page: Page, window: u64) -> bool {
        self.windows.get(&page) == Some(&window) && self.loaded(page)
    }
}

/// 一个页面最近的崩溃。
#[derive(Default)]
struct Crashes(Vec<Instant>);

impl Crashes {
    const WINDOW: Duration = Duration::from_secs(60);
    const LIMIT: usize = 3;

    fn record(&mut self, now: Instant) -> bool {
        self.0.retain(|crash| now.duration_since(*crash) < Self::WINDOW);
        self.0.push(now);
        self.0.len() <= Self::LIMIT
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_packaged_pages_may_be_shown() {
        let own = if cfg!(windows) { "http://tauri.localhost" } else { "tauri://localhost" };
        assert!(is_page(&format!("{own}/index.html").parse().unwrap()));
        assert!(is_page(&format!("{own}/settings.html?x=1#y").parse().unwrap()));
        for url in [
            "https://example.com/",
            "http://localhost/index.html",
            "http://tauri.localhost.example.com/",
            "about:blank",
            "file:///etc/hosts",
            "data:text/html,x",
            "javascript:alert(1)",
        ] {
            assert!(!is_page(&url.parse().unwrap()), "{url}");
        }
    }

    #[test]
    fn the_pairing_page_is_told_which_request_it_asks_about() {
        assert_eq!(address(Page::Main, None), "index.html");
        assert_eq!(address(Page::Pairing, None), "pairing.html");
        assert_eq!(address(Page::Pairing, Some("01JG-x")), "pairing.html?request=01JG-x");
        // 编号来自 Hub，不管是什么都只是一个参数。
        assert_eq!(address(Page::Pairing, Some("a&b=/c#d")), "pairing.html?request=a%26b%3D%2Fc%23d");
    }

    #[test]
    fn a_window_is_shown_once_by_its_page_or_its_deadline() {
        let mut unseen = Unseen::default();
        let first = unseen.add(Page::Settings);
        assert!(unseen.contains(Page::Settings) && !unseen.contains(Page::Main));
        assert!(unseen.loaded(Page::Settings));
        assert!(!unseen.loaded(Page::Settings) && !unseen.forget(Page::Settings, first));

        let second = unseen.add(Page::Settings);
        assert!(unseen.forget(Page::Settings, second));
        assert!(!unseen.loaded(Page::Settings));
    }

    #[test]
    fn a_closed_window_does_not_affect_the_next_one_of_its_page() {
        let mut unseen = Unseen::default();
        let closed = unseen.add(Page::Settings);
        assert!(unseen.forget(Page::Settings, closed));
        let current = unseen.add(Page::Settings);
        assert!(!unseen.forget(Page::Settings, closed));
        assert!(unseen.contains(Page::Settings));
        assert!(unseen.forget(Page::Settings, current));
    }

    #[test]
    fn a_page_that_keeps_crashing_is_given_up() {
        let mut crashes = Crashes::default();
        let start = Instant::now();
        let after = |seconds| start + Duration::from_secs(seconds);
        assert!(crashes.record(after(0)));
        assert!(crashes.record(after(1)));
        assert!(crashes.record(after(2)));
        assert!(!crashes.record(after(3)));
        // 很久以后偶尔一次又可以重新加载。
        assert!(crashes.record(after(200)));
    }
}
