//! 场景里的操作系统：平台接口的实现，数据全部来自评测进程。
//!
//! 窗口清单、输入计数、前台应用随每一拍送来，读的时候直接给出；画面与控件树只在采集器要的时候才向评测要。

use std::sync::{Arc, Mutex};

use amai_node_core::capture::{AxCapture, AxSnapshot, AxUnavailable};
use amai_node_core::geometry::DisplayGeometry;
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{
    AccessibilityReader, AxReadLimits, AxTarget, CapturedFrame, EventCounterSample, EventCounterSource, FrontmostApp,
    FrontmostAppSource, IdleTimeSource, RawWindow, ScreenCapture, ScreenCaptureError, ScreenCaptureRequest,
    ScreenSource, SecureInput, SecureInputDetector, Subscription, WindowListError, WindowListSnapshot,
    WindowListSource,
};
use futures::FutureExt;
use futures::future::BoxFuture;

use super::link::Link;
use super::protocol::{AxReading, Beat, FromBench, ToBench};

pub struct ScenarioSystem {
    link: Arc<Link>,
    state: Mutex<State>,
}

struct State {
    windows: Vec<RawWindow>,
    displays: Vec<DisplayGeometry>,
    frontmost: Option<FrontmostApp>,
    counters: EventCounterSample,
    idle_seconds: f64,
    key_idle_seconds: Option<f64>,
    is_secure_input: bool,
    is_locked: bool,
}

impl ScenarioSystem {
    pub fn new(link: Arc<Link>) -> Self {
        let state = State {
            windows: Vec::new(),
            displays: Vec::new(),
            frontmost: None,
            counters: EventCounterSample::default(),
            idle_seconds: 0.0,
            key_idle_seconds: None,
            is_secure_input: false,
            is_locked: false,
        };
        Self { link, state: Mutex::new(state) }
    }

    pub fn update(&self, beat: &mut Beat) {
        let mut state = self.state.lock().unwrap();
        state.counters = beat.counters.into();
        state.idle_seconds = beat.idle_seconds;
        state.key_idle_seconds = beat.key_idle_seconds;
        state.is_secure_input = beat.is_secure_input;
        state.is_locked = beat.is_locked;
        if let Some(desktop) = beat.desktop.take() {
            state.windows = desktop.windows.into_iter().map(RawWindow::from).collect();
            state.displays = desktop.displays.into_iter().map(DisplayGeometry::from).collect();
            state.frontmost = desktop.frontmost.map(FrontmostApp::from);
        }
    }

    pub fn is_locked(&self) -> bool {
        self.state.lock().unwrap().is_locked
    }

    async fn ask(&self, message: impl FnOnce(u64) -> ToBench) -> Result<super::link::Message, ScreenCaptureError> {
        let gone = |_| ScreenCaptureError::Failed("the evaluation process is gone".into());
        self.link.request(message, &[]).map_err(gone)?.await.map_err(|_| gone(super::link::Disconnected))
    }
}

fn unexpected() -> ScreenCaptureError {
    ScreenCaptureError::Failed("the evaluation process sent an unusable picture".into())
}

impl ScreenSource for ScenarioSystem {
    fn capture_displays(
        &self,
        request: ScreenCaptureRequest,
    ) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>> {
        async move {
            let target_height = request.target_height;
            let answer = self.ask(|id| ToBench::NeedScreen { id, target_height }).await?;
            let (FromBench::Screen { frames, focus_display_id, .. }, mut body) = answer else {
                return Err(unexpected());
            };
            let frames = frames
                .into_iter()
                .map(|frame| {
                    let image = frame.image.take(&mut body)?;
                    Some(CapturedFrame { display_id: frame.display_id, image })
                })
                .collect::<Option<Vec<_>>>()
                .ok_or_else(unexpected)?;
            if frames.is_empty() {
                Err(ScreenCaptureError::NoDisplay)
            } else {
                Ok(ScreenCapture { frames, focus_display_id })
            }
        }
        .boxed()
    }

    fn capture_window(
        &self,
        window_id: u32,
        max_height: u32,
    ) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>> {
        async move {
            let answer = self.ask(|id| ToBench::NeedWindow { id, window_id, max_height }).await?;
            let (FromBench::Window { image, .. }, mut body) = answer else { return Err(unexpected()) };
            image.map(|image| image.take(&mut body).ok_or_else(unexpected)).transpose()
        }
        .boxed()
    }
}

impl AccessibilityReader for ScenarioSystem {
    fn read(&self, target: &AxTarget, limits: &AxReadLimits) -> AxCapture {
        let window_id = target.window_id;
        let answer = self
            .link
            .request(|id| ToBench::NeedAccessibility { id, window_id }, &[])
            .ok()
            .and_then(|answer| answer.blocking_recv().ok());
        match answer {
            Some((FromBench::Accessibility { reading: AxReading::Snapshot(tree), .. }, _)) => {
                let mut tree = AxSnapshot::from(tree);
                // 核对是不是无痕窗口时只问最上面的一层：把整棵树给它，页面里的文字会被当成窗口的标题。
                // 其余的上限不管：场景里的树总是读得完，Swift 版的评测也是这样。
                tree.nodes.retain(|node| node.depth <= limits.max_depth);
                Ok(tree)
            }
            Some((FromBench::Accessibility { reading: AxReading::Unavailable(reason), .. }, _)) => Err(reason.into()),
            Some(_) | None => Err(AxUnavailable::Unresponsive),
        }
    }
}

impl WindowListSource for ScenarioSystem {
    fn snapshot(&self) -> Result<WindowListSnapshot, WindowListError> {
        let state = self.state.lock().unwrap();
        if state.displays.is_empty() {
            return Err(WindowListError::NoDisplay);
        }
        Ok(WindowListSnapshot { windows: state.windows.clone(), displays: state.displays.clone() })
    }
}

impl EventCounterSource for ScenarioSystem {
    fn sample(&self) -> EventCounterSample {
        self.state.lock().unwrap().counters
    }

    /// 评测按 macOS 的实测给数：系统的计数每 500 ms 才更新一次。
    fn update_interval(&self) -> f64 {
        0.5
    }
}

impl IdleTimeSource for ScenarioSystem {
    fn seconds_since_last_input(&self) -> f64 {
        self.state.lock().unwrap().idle_seconds
    }

    fn seconds_since_last_key_down(&self) -> Option<f64> {
        self.state.lock().unwrap().key_idle_seconds
    }
}

impl SecureInputDetector for ScenarioSystem {
    fn secure_input(&self) -> SecureInput {
        if self.state.lock().unwrap().is_secure_input { SecureInput::Active } else { SecureInput::Inactive }
    }
}

impl FrontmostAppSource for ScenarioSystem {
    fn frontmost_app(&self) -> Option<FrontmostApp> {
        self.state.lock().unwrap().frontmost.clone()
    }

    /// 切换由每一拍的通知直接交给触发循环。
    fn on_activation(&self, _: Arc<dyn Fn(FrontmostApp) + Send + Sync>) -> Subscription {
        Subscription::new(|| {})
    }
}

#[cfg(test)]
mod tests {
    use std::io::pipe;

    use amai_node_core::geometry::Rect;
    use serde_json::{Value, json};

    use super::super::protocol::{read_frame, write_frame};
    use super::*;

    #[test]
    fn a_shallow_read_gets_only_the_top_of_the_tree() {
        let (input, mut to_node) = pipe().unwrap();
        let (mut from_node, output) = pipe().unwrap();
        let (link, _commands) = Link::open(input, output);
        let bench = std::thread::spawn(move || {
            for _ in 0..2 {
                let need = read_frame(&mut from_node).unwrap().unwrap();
                let need: Value = serde_json::from_slice(&need.header).unwrap();
                let node = |depth: u32, value: &str| json!({"role": "AXGroup", "value": value, "depth": depth, "childCount": 1, "isFocused": false});
                let nodes = [node(0, "window"), node(1, "toolbar"), node(2, "page")];
                let reading = json!({"snapshot": {"nodes": nodes, "elapsedMs": 4}});
                let answer = json!({"type": "accessibility", "id": need["id"], "reading": reading});
                write_frame(&mut to_node, &serde_json::to_vec(&answer).unwrap(), &[]).unwrap();
            }
        });
        let frame = Rect::new(0.0, 0.0, 10.0, 10.0);
        let target = AxTarget { window_id: 1, pid: 2, title: None, frame, visible_region: vec![frame] };
        let system = ScenarioSystem::new(link);
        let texts = |limits: AxReadLimits| system.read(&target, &limits).unwrap().text();
        assert_eq!(texts(AxReadLimits { max_depth: 1, max_nodes: 3, ..Default::default() }), "window\ntoolbar");
        assert_eq!(texts(AxReadLimits::default()), "window\ntoolbar\npage");
        bench.join().unwrap();
    }
}
