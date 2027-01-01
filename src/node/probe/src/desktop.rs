//! 合成的桌面：代替系统的屏幕、窗口清单、控件树与输入。内容全部虚构。
//!
//! 文字用系统的字体真的画出来，所以识别、封装、编码与之后的一切都是正式的：不看用户屏幕上的任何东西，就能让整个 Node
//! 长时间地真正运行（界面开发、端到端测试、稳定性与资源的测量）。
//!
//! 像一个人在工作：每隔几秒写下一行，过一阵换一个应用；一个被排除的应用始终露着一角。

use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

use ab_glyph::{Font, FontVec, Glyph, PxScale, ScaleFont, point};
use amai_node_core::capture::{AxCapture, AxNode, AxSnapshot, AxUnavailable};
use amai_node_core::geometry::{DisplayGeometry, Point, Rect};
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{
    AccessibilityReader, AxReadLimits, AxTarget, CapturedFrame, EventCounterSample, EventCounterSource, FocusReading,
    FrontmostApp, FrontmostAppSource, IdleTimeSource, Permission, PermissionSource, PermissionStatus, RawWindow,
    ScreenCapture, ScreenCaptureError, ScreenCaptureRequest, ScreenSource, SecureInput, SecureInputDetector,
    SelectionSource, Subscription, SystemEvent, SystemEventSource, WindowListError, WindowListSnapshot,
    WindowListSource,
};
use futures::FutureExt;
use futures::future::BoxFuture;

use crate::Result;
use crate::synthetic::SECRET;

/// 屏幕的大小（点）与像素倍数。
const DISPLAY: Rect = Rect::new(0.0, 0.0, 1440.0, 900.0);
const PIXELS_PER_POINT: f64 = 2.0;
const DISPLAY_ID: u32 = 1;

/// 写几行之后换下一个应用。
const LINES_PER_VISIT: usize = 9;

const BACKGROUND: Color = [66, 58, 52];
const TITLE_BAR: Color = [232, 230, 228];
const TITLE_INK: Color = [70, 66, 62];
const TITLE_BAR_HEIGHT: f64 = 28.0;
const LINE_HEIGHT: f64 = 32.0;
const FONT_SIZE: f64 = 18.0;

/// B、G、R。
type Color = [u8; 3];

struct App {
    /// macOS 与 Windows 上的应用标识。
    ids: [&'static str; 2],
    name: &'static str,
    paper: Color,
    ink: Color,
    titles: &'static [&'static str],
    lines: &'static [&'static str],
}

impl App {
    fn id(&self) -> &'static str {
        self.ids[usize::from(cfg!(windows))]
    }
}

const APPS: &[App] = &[
    App {
        ids: ["com.apple.Notes", "notepad.exe"],
        name: "Notes",
        paper: [240, 250, 254],
        ink: [40, 40, 40],
        titles: &["周会纪要", "搬家清单", "读书笔记：城市与水"],
        lines: &[
            "参加：林小雨、佐藤遥、周明",
            "网站的首页下周三之前改完",
            "佐藤负责日文的文案，周明负责测试",
            "下次会议改到周四下午三点",
            "预算还差两万日元，月底之前确认",
            "图书馆的场地已经订好，可以坐四十人",
            "请小雨把海报的初稿发到群里",
            "报名截止到一月十五日",
            "需要再买两盏台灯和一块白板",
            "周末去看新房子的采光",
        ],
    },
    App {
        ids: ["com.google.Chrome", "chrome.exe"],
        name: "Google Chrome",
        paper: [255, 255, 255],
        ink: [48, 36, 32],
        titles: &["How rivers shape a city", "天气预报 一周", "東京の古い橋を歩く"],
        lines: &[
            "Most old towns grew where a river could be crossed.",
            "The first bridge was built of timber in 1659.",
            "Markets followed the ferries, then the warehouses.",
            "周三有小雨，最高气温九度，出门记得带伞",
            "周五转晴，早晚温差较大",
            "川沿いの倉庫は、いまは小さな美術館になっている。",
            "橋の上から見る夕焼けがいちばんきれいだ。",
            "Flood walls rose in the 1960s and hid the water.",
            "Today the banks are being opened up again.",
        ],
    },
    App {
        ids: ["com.microsoft.VSCode", "Code.exe"],
        name: "Code",
        paper: [38, 32, 30],
        ink: [220, 214, 208],
        titles: &["tide_table.py — lantern", "README.md — lantern", "test_tide_table.py — lantern"],
        lines: &[
            "def next_high_tide(station, after):",
            "    \"\"\"The first high tide after the given time.\"\"\"",
            "    for row in table_of(station):",
            "        if row.time > after and row.is_high:",
            "            return row",
            "    raise LookupError(station)",
            "# TODO: 夏令时切换的那一天要另外处理",
            "assert next_high_tide(\"Harumi\", noon).height > 1.5",
            "print(f\"{station}: {row.height:.2f} m\")",
        ],
    },
    App {
        ids: ["com.apple.Terminal", "WindowsTerminal.exe"],
        name: "Terminal",
        paper: [24, 20, 18],
        ink: [170, 232, 150],
        titles: &["lantern — zsh — 120×40"],
        lines: &[
            "$ python -m pytest -q",
            "24 passed in 1.32s",
            "$ git status --short",
            " M tide_table.py",
            // 假凭据，格式像真的：封装时要在文字与图像里都涂掉。
            SECRET_LINE,
            "$ python tide_table.py --station Harumi",
            "Harumi: 1.84 m at 05:12",
            "$ ls data",
            "stations.csv  tides-2026.csv",
        ],
    },
];

const SECRET_LINE: &str = "\u{0}";

/// 被排除的应用（缺省名单里有它）：它的内容不应出现在任何地方。
const EXCLUDED: App = App {
    ids: ["com.1password.1password", "1Password.exe"],
    name: "1Password",
    paper: [180, 90, 30],
    ink: [255, 255, 255],
    titles: &["1Password"],
    lines: &["NEVER-CAPTURED", "NEVER-CAPTURED", "NEVER-CAPTURED"],
};

struct Window {
    app: &'static App,
    id: u32,
    title: &'static str,
    lines: Vec<String>,
    frame: Rect,
}

impl Window {
    fn pid(&self) -> u32 {
        self.id + 70_000
    }

    fn raw(&self) -> RawWindow {
        RawWindow {
            window_id: self.id,
            pid: self.pid(),
            is_owner_known: true,
            app_id: Some(self.app.id().into()),
            app_name: Some(self.app.name.into()),
            title: Some(self.title.into()),
            frame: self.frame,
            layer: 0,
            alpha: 1.0,
        }
    }

    fn line_frame(&self, row: usize) -> Rect {
        #[expect(clippy::cast_precision_loss, reason = "a window has a few dozen rows")]
        let y = self.frame.y + TITLE_BAR_HEIGHT + 14.0 + LINE_HEIGHT * row as f64;
        Rect::new(self.frame.x + 24.0, y, self.frame.width - 48.0, LINE_HEIGHT)
    }
}

struct State {
    /// 从前到后。最前面的一个有焦点。
    windows: Vec<Window>,
    visit: usize,
    counters: EventCounterSample,
    last_input: Instant,
    /// 最近一次画好的画面与它的高度。内容变化时作废。
    picture: Option<(u32, PixelImage)>,
}

type ActivationHandler = Arc<dyn Fn(FrontmostApp) + Send + Sync>;

pub struct Desktop {
    font: FontVec,
    state: Mutex<State>,
    activations: Mutex<Vec<ActivationHandler>>,
    drawn: Mutex<Drawn>,
}

/// 画这个桌面花掉的时间。真实的桌面由系统画：量 Node 的 CPU 时要减去这一份。
#[derive(Default)]
struct Drawn {
    pictures: u32,
    took: Duration,
}

impl Desktop {
    /// 打开桌面，从现在起每隔 `pace` 写下一行，直到被释放。
    pub fn open(pace: Duration) -> Result<Arc<Self>> {
        let desktop = Arc::new(Self::still()?);
        tokio::spawn(work(Arc::downgrade(&desktop), pace));
        Ok(desktop)
    }

    fn still() -> Result<Self> {
        let window = |app: &'static App, id, frame| Window { app, id, title: app.titles[0], lines: Vec::new(), frame };
        let mut windows: Vec<Window> = (0u32..)
            .zip(APPS)
            .map(|(order, app)| {
                let offset = 36.0 * f64::from(order);
                window(app, 100 + order, Rect::new(60.0 + offset, 50.0 + offset, 980.0, 640.0))
            })
            .collect();
        let mut excluded = window(&EXCLUDED, 200, Rect::new(1090.0, 560.0, 320.0, 260.0));
        excluded.lines = EXCLUDED.lines.iter().map(ToString::to_string).collect();
        windows.push(excluded);
        let state = State {
            windows,
            visit: 0,
            counters: EventCounterSample { mouse_location: Some(Point::new(600.0, 400.0)), ..Default::default() },
            last_input: Instant::now(),
            picture: None,
        };
        Ok(Self {
            font: system_font()?,
            state: Mutex::new(state),
            activations: Mutex::default(),
            drawn: Mutex::default(),
        })
    }

    /// 写下一行；写够了就换到另一个应用，打开它的下一份内容。
    fn advance(&self) {
        let activated = {
            let mut state = self.state.lock().unwrap();
            let is_done = state.windows[0].lines.len() >= LINES_PER_VISIT;
            if is_done {
                state.visit += 1;
                let visit = state.visit;
                // 轮到的那个应用提到最前面，被排除的始终在最后。
                let next = state.windows.iter().position(|window| window.app.id() == APPS[visit % APPS.len()].id());
                let mut window = state.windows.remove(next.expect("every app has a window"));
                window.title = window.app.titles[visit / APPS.len() % window.app.titles.len()];
                window.lines.clear();
                state.windows.insert(0, window);
                state.counters.left_mouse_down += 1;
            }
            let visit = state.visit;
            let window = &mut state.windows[0];
            let line = window.app.lines[(visit + window.lines.len()) % window.app.lines.len()];
            // 每次来都有不一样的内容：同样的文字会被认作已经保存过的。
            window.lines.push(match (window.lines.len(), line) {
                (0, _) => format!("{} · {}", window.title, visit + 1),
                (_, SECRET_LINE) => format!("$ export ANTHROPIC_API_KEY={SECRET}"),
                (_, line) => line.to_owned(),
            });
            state.counters.key_down += 12;
            state.last_input = Instant::now();
            state.picture = None;
            is_done.then(|| frontmost(&state.windows[0]))
        };
        if let Some(app) = activated {
            let handlers = self.activations.lock().unwrap().clone();
            handlers.iter().for_each(|handler| handler(app.clone()));
        }
    }

    /// 画 `windows`（从后到前）。画的时候不等待任何东西，所以花掉的时间就是用掉的 CPU。
    fn draw<'a>(&self, area: Rect, scale: f64, windows: impl Iterator<Item = &'a Window>) -> PixelImage {
        let started = Instant::now();
        let mut canvas = Canvas::new(area, scale, BACKGROUND);
        windows.for_each(|window| canvas.draw(window, &self.font));
        let mut drawn = self.drawn.lock().unwrap();
        drawn.pictures += 1;
        drawn.took += started.elapsed();
        if drawn.pictures.is_multiple_of(50) {
            let seconds = drawn.took.as_secs_f64();
            tracing::info!(pictures = drawn.pictures, seconds, "drawing the synthetic desktop");
        }
        canvas.image
    }

    fn screenshot(&self, target_height: u32) -> PixelImage {
        let mut state = self.state.lock().unwrap();
        if let Some((height, picture)) = &state.picture
            && *height == target_height
        {
            return picture.clone();
        }
        let scale = PIXELS_PER_POINT.min(f64::from(target_height.max(2)) / DISPLAY.height);
        let picture = self.draw(DISPLAY, scale, state.windows.iter().rev());
        state.picture = Some((target_height, picture.clone()));
        picture
    }
}

/// 桌面还在时每隔一会儿往前走一步。
async fn work(desktop: Weak<Desktop>, pace: Duration) {
    let mut pace = tokio::time::interval(pace);
    loop {
        pace.tick().await;
        let Some(desktop) = desktop.upgrade() else { return };
        desktop.advance();
    }
}

fn frontmost(window: &Window) -> FrontmostApp {
    FrontmostApp { name: Some(window.app.name.into()), app_id: Some(window.app.id().into()), pid: window.pid() }
}

// MARK: 画面

struct Canvas {
    image: PixelImage,
    origin: Point,
    scale: f64,
}

impl Canvas {
    fn new(area: Rect, scale: f64, background: Color) -> Self {
        // 编码器要求偶数的宽高。
        let even = |length: f64| ((length * scale / 2.0).round() as u32).max(1) * 2;
        let image = PixelImage::filled(even(area.width), even(area.height), background);
        Self { image, origin: Point::new(area.x, area.y), scale }
    }

    fn draw(&mut self, window: &Window, font: &FontVec) {
        let bar = Rect::new(window.frame.x, window.frame.y, window.frame.width, TITLE_BAR_HEIGHT);
        self.fill(&window.frame, window.app.paper);
        self.fill(&bar, TITLE_BAR);
        self.write(font, Point::new(bar.x + 24.0, bar.y + 5.0), 14.0, TITLE_INK, window.title, &window.frame);
        for (row, line) in window.lines.iter().enumerate() {
            let place = window.line_frame(row);
            self.write(font, Point::new(place.x, place.y), FONT_SIZE, window.app.ink, line, &window.frame);
        }
    }

    /// 画面里的像素范围：左、上、右、下。
    fn pixels(&self, area: &Rect) -> [u32; 4] {
        let edge = |value: f64, limit: u32| (value * self.scale).round().clamp(0.0, f64::from(limit)) as u32;
        let (width, height) = (self.image.width(), self.image.height());
        [
            edge(area.x - self.origin.x, width),
            edge(area.y - self.origin.y, height),
            edge(area.max_x() - self.origin.x, width),
            edge(area.max_y() - self.origin.y, height),
        ]
    }

    fn fill(&mut self, area: &Rect, [b, g, r]: Color) {
        let [left, top, right, bottom] = self.pixels(area);
        let stride = self.image.stride();
        let pixels = self.image.make_mut();
        for y in top..bottom {
            let start = y as usize * stride;
            let (row, _) = pixels[start + left as usize * 4..start + right as usize * 4].as_chunks_mut();
            row.fill([b, g, r, 255]);
        }
    }

    fn write(&mut self, font: &FontVec, at: Point, size: f64, ink: Color, text: &str, clip: &Rect) {
        let [left, top, right, bottom] = self.pixels(clip);
        let scale = PxScale::from((size * self.scale) as f32);
        let font = font.as_scaled(scale);
        let mut caret = point(
            ((at.x - self.origin.x) * self.scale) as f32,
            ((at.y - self.origin.y) * self.scale) as f32 + font.ascent(),
        );
        let stride = self.image.stride();
        let pixels = self.image.make_mut();
        for character in text.chars() {
            let id = font.glyph_id(character);
            let glyph: Glyph = id.with_scale_and_position(scale, caret);
            caret.x += font.h_advance(id);
            let Some(outline) = font.outline_glyph(glyph) else { continue };
            let corner = outline.px_bounds().min;
            outline.draw(|x, y, coverage| {
                let (x, y) = (corner.x as i64 + i64::from(x), corner.y as i64 + i64::from(y));
                if x < left.into() || x >= right.into() || y < top.into() || y >= bottom.into() {
                    return;
                }
                let start = y as usize * stride + x as usize * 4;
                for (value, ink) in pixels[start..start + 3].iter_mut().zip(ink) {
                    let mixed = f32::from(*value) * (1.0 - coverage) + f32::from(ink) * coverage;
                    *value = mixed.round().clamp(0.0, 255.0) as u8;
                }
            });
        }
    }
}

/// 中文、日文与英文都有的一款系统字体。
fn system_font() -> Result<FontVec> {
    const CANDIDATES: &[&str] = if cfg!(windows) {
        &[r"C:\Windows\Fonts\msyh.ttc", r"C:\Windows\Fonts\YuGothM.ttc", r"C:\Windows\Fonts\arial.ttf"]
    } else {
        &["/System/Library/Fonts/Hiragino Sans GB.ttc", "/System/Library/Fonts/Supplemental/Arial Unicode.ttf"]
    };
    let bytes = CANDIDATES.iter().find_map(|path| std::fs::read(path).ok());
    Ok(FontVec::try_from_vec_and_index(bytes.ok_or("no usable font on this system")?, 0)?)
}

// MARK: 平台接口

impl ScreenSource for Desktop {
    fn capture_displays(
        &self,
        request: ScreenCaptureRequest,
    ) -> BoxFuture<'_, std::result::Result<ScreenCapture, ScreenCaptureError>> {
        async move {
            // 被排除的窗口照样画进去：涂黑是核心的事，合成的画面正好用来看它做没做。
            let image = self.screenshot(request.target_height);
            let frames = vec![CapturedFrame { display_id: DISPLAY_ID, image }];
            Ok(ScreenCapture { frames, focus_display_id: Some(DISPLAY_ID) })
        }
        .boxed()
    }

    fn capture_window(
        &self,
        window_id: u32,
        max_height: u32,
    ) -> BoxFuture<'_, std::result::Result<Option<PixelImage>, ScreenCaptureError>> {
        async move {
            let state = self.state.lock().unwrap();
            Ok(state.windows.iter().find(|window| window.id == window_id).map(|window| {
                let scale = PIXELS_PER_POINT.min(f64::from(max_height.max(2)) / window.frame.height);
                self.draw(window.frame, scale, std::iter::once(window))
            }))
        }
        .boxed()
    }
}

impl WindowListSource for Desktop {
    fn snapshot(&self) -> std::result::Result<WindowListSnapshot, WindowListError> {
        let windows = self.state.lock().unwrap().windows.iter().map(Window::raw).collect();
        Ok(WindowListSnapshot { windows, displays: vec![DisplayGeometry { display_id: DISPLAY_ID, bounds: DISPLAY }] })
    }
}

impl AccessibilityReader for Desktop {
    fn read(&self, target: &AxTarget, limits: &AxReadLimits) -> AxCapture {
        let state = self.state.lock().unwrap();
        let window = state.windows.iter().find(|window| window.id == target.window_id);
        let window = window.ok_or(AxUnavailable::WindowNotFound)?;
        let node = |platform_role: &str, value: &str, frame, depth| AxNode {
            platform_role: platform_role.into(),
            editable: None,
            title: (depth == 0).then(|| value.to_owned()),
            value: (depth > 0).then(|| value.to_owned()),
            description: None,
            frame: Some(frame),
            depth,
            child_count: 0,
            is_focused: false,
        };
        let mut nodes = vec![node("AXWindow", window.title, window.frame, 0)];
        let is_visible = |frame: &Rect| target.visible_region.iter().any(|region| region.intersects(frame));
        let lines = window.lines.iter().enumerate().map(|(row, line)| (window.line_frame(row), line));
        let lines = lines.filter(|(frame, _)| limits.max_depth > 0 && is_visible(frame));
        nodes.extend(lines.map(|(frame, line)| node("AXStaticText", line, frame, 1)));
        Ok(AxSnapshot { nodes, ..Default::default() })
    }
}

impl EventCounterSource for Desktop {
    fn sample(&self) -> EventCounterSample {
        self.state.lock().unwrap().counters
    }

    fn update_interval(&self) -> f64 {
        0.0
    }
}

impl IdleTimeSource for Desktop {
    fn seconds_since_last_input(&self) -> f64 {
        self.state.lock().unwrap().last_input.elapsed().as_secs_f64()
    }
}

impl SecureInputDetector for Desktop {
    fn secure_input(&self) -> SecureInput {
        SecureInput::Inactive
    }
}

impl FrontmostAppSource for Desktop {
    fn frontmost_app(&self) -> Option<FrontmostApp> {
        Some(frontmost(&self.state.lock().unwrap().windows[0]))
    }

    fn on_activation(&self, handler: ActivationHandler) -> Subscription {
        // 与桌面一起结束：Node 重新打开时换一块新的桌面。
        self.activations.lock().unwrap().push(handler);
        Subscription::new(|| {})
    }
}

/// 不睡眠，不锁屏。
impl SystemEventSource for Desktop {
    fn subscribe(&self, handler: Arc<dyn Fn(SystemEvent) + Send + Sync>) -> Subscription {
        // 留着它，虽然从不通知：丢掉就是"再也不会知道有没有锁屏"，核心因此不采集。
        Subscription::new(move || drop(handler))
    }
}

impl PermissionSource for Desktop {
    fn status(&self, _: Permission) -> PermissionStatus {
        PermissionStatus::Granted
    }

    fn request(&self, _: Permission) -> bool {
        true
    }

    fn open_settings(&self, _: Permission) {}
}

/// 选中的总是刚写下的那一行。
impl SelectionSource for Desktop {
    fn read(&self, _: &FrontmostApp, _: bool) -> FocusReading {
        let state = self.state.lock().unwrap();
        let window = &state.windows[0];
        FocusReading {
            window_title: Some(window.title.into()),
            selected_text: window.lines.last().cloned(),
            selection_is_copied: false,
        }
    }
}

#[cfg(test)]
mod tests {
    use amai_node_core::config::ExclusionConfiguration;
    use amai_node_core::instance::Os;

    use super::*;

    #[test]
    fn it_moves_from_app_to_app_and_never_shows_the_same_page_twice() {
        let desktop = Desktop::still().unwrap();
        let mut pages = std::collections::HashSet::new();
        let mut apps = std::collections::HashSet::new();
        for _ in 0..40 {
            for _ in 0..LINES_PER_VISIT {
                desktop.advance();
            }
            let state = desktop.state.lock().unwrap();
            assert!(pages.insert(state.windows[0].lines[0].clone()), "the page was shown before");
            apps.insert(state.windows[0].app.name);
            assert_eq!(state.windows.last().unwrap().app.name, EXCLUDED.name);
        }
        assert_eq!(apps.len(), APPS.len());
    }

    #[test]
    fn the_excluded_app_is_excluded_by_default() {
        let defaults = ExclusionConfiguration::default_for(Os::CURRENT).app_ids;
        assert!(defaults.iter().any(|id| id.eq_ignore_ascii_case(EXCLUDED.id())), "{defaults:?}");
        assert!(APPS.iter().all(|app| !defaults.iter().any(|id| id.eq_ignore_ascii_case(app.id()))));
    }

    #[tokio::test]
    async fn the_picture_has_the_requested_size_and_changes_with_the_content() {
        let desktop = Desktop::still().unwrap();
        let picture = async |height| {
            let request = ScreenCaptureRequest { target_height: height, ..Default::default() };
            desktop.capture_displays(request).await.unwrap().frames.remove(0).image
        };
        let small = picture(720).await;
        assert_eq!((small.width(), small.height()), (1152, 720));
        // 屏幕只有 1800 像素高，不会放大。
        assert_eq!(picture(2160).await.height(), 1800);
        assert_eq!(picture(720).await.bytes(), small.bytes());
        desktop.advance();
        assert_ne!(picture(720).await.bytes(), small.bytes());
    }
}
