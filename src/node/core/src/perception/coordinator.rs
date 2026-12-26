//! 记录的开始、暂停与停止，以及它此刻的状态。
//!
//! 怎样采在 [`super::capturer`]，什么时候采在 [`super::trigger`]，这里决定它们什么时候运行：
//!
//! - 从不自己开始：建立之后不采集，直到有人要求。
//! - 暂停、停止返回时，进行中的采集已经作废，写入中的分段已经收尾。
//! - 锁屏、睡眠、电量过低时收尾并丢掉手里的画面，恢复之后接着采。
//! - 暂停期间按截图间隔留下"用户暂停"的占位：时间线据此知道这一段是用户关掉的，不是缺了数据。

#[cfg(test)]
pub(crate) mod fixtures;
#[cfg(test)]
mod tests;

use std::panic::AssertUnwindSafe;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::node as pb;
use futures::FutureExt;
use jiff::Timestamp;
use tokio::sync::{oneshot, watch};
use tokio::task::spawn_blocking;
use tokio::time::{Instant, sleep, sleep_until, timeout};
use tokio_util::task::AbortOnDropHandle;

use super::capturer::{
    CaptureConditions, CaptureOutputs, CaptureSettings, CaptureSources, CaptureStats, ScreenCapturer,
};
use super::extraction::BatchSink;
use super::heavy_work::HeavyWorkPolicy;
use super::interaction::InteractionMonitor;
use super::live::{LiveContext, TargetApp};
use super::power::{PowerMonitor, PowerProfile};
use super::privacy::ExclusionRules;
use super::spool::{RawSpool, SpoolError};
use super::system_state::{CaptureGate, SystemStateMonitor};
use super::trigger::{CaptureFeedback, CaptureHandler, CaptureRequest, TriggerConfig, TriggerInputs, TriggerLoop};
use crate::capture::TriggerKind;
use crate::clock::Clock;
use crate::config::{CaptureTrigger, ScreenConfiguration};
use crate::platform::{EventCounterSource, Platform, PowerSource, ScreenCaptureError, Subscription, SystemEventSource};
use crate::wire::timestamp;

/// 过期与超量的原始画面隔多久清理一次。
const PURGE_INTERVAL: Duration = Duration::from_secs(3600);
/// 停止时，等已经截到的批次交给下游的时限：平时几百毫秒，不值得让用户等着退出。
const DELIVERY_LIMIT: Duration = Duration::from_secs(2);
/// 连续失败这么多次才说"截图失败"：偶尔一次会自己恢复。
const FAILING_AFTER: u32 = 3;

// MARK: 对外的类型

/// 记录用到的平台能力。
pub struct CoordinatorSources {
    pub capture: CaptureSources,
    pub counters: Arc<dyn EventCounterSource>,
    pub power: Arc<dyn PowerSource>,
    pub system: Arc<dyn SystemEventSource>,
}

impl CoordinatorSources {
    /// `target` 与助手的实时上下文是同一个。
    pub fn new(platform: &Platform, target: Arc<TargetApp>, clock: Arc<dyn Clock>) -> Self {
        Self {
            capture: CaptureSources::new(platform, target, clock),
            counters: platform.counters.clone(),
            power: platform.power.clone(),
            system: platform.system.clone(),
        }
    }
}

pub struct CoordinatorOptions {
    pub sources: CoordinatorSources,
    pub spool: Arc<RawSpool>,
    /// 批次的下游：封装与发件箱。
    pub sink: Arc<dyn BatchSink>,
    /// 助手的实时上下文，用得上后台刚截到的画面。
    pub live: Arc<LiveContext>,
    pub screen: ScreenConfiguration,
    pub rules: ExclusionRules,
    /// 用电池时也立即识别文字：发布前的隔离验证要在任何一台机器上得到同样的结果。
    pub always_recognizes: bool,
    /// 一建立就让系统加载识别文字的模型，不论什么时候开始记录、现在能不能做重活：那时的第一次识别不必再等它。
    pub warms_up_recognizer: bool,
}

/// 给界面的状态。只有种类，没有采到的内容。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct CaptureState {
    pub recording: pb::Recording,
    /// 最近一次没有截成的原因，截到之后清掉。
    pub last_error: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    /// 还没有人要求开始。
    Idle,
    Recording,
    Paused,
    /// 不会再离开这个阶段。
    Stopped,
}

// MARK: 协调器

/// 释放即停止，但不等收尾：正常退出要先 [`stop`](Self::stop)。
///
/// 开始、暂停与停止可以同时来自几处（菜单、设置、Hub 的状态）：依次执行，以最后一次要求为准。它们返回时已经生效，
/// 要求的一方中途走开也照样做完。
pub struct Coordinator {
    inner: Arc<Inner>,
    _activations: Subscription,
    _tasks: [AbortOnDropHandle<()>; 2],
}

struct Inner {
    shared: Arc<Shared>,
    counters: Arc<dyn EventCounterSource>,
    trigger: CaptureTrigger,
    /// 最后一次要求的阶段。
    wanted: Mutex<Phase>,
    /// 按操作触发的采集。第一次开始记录时才建立，之后只暂停。
    triggers: Mutex<Option<TriggerLoop>>,
    /// 收到过多少次激活的通知。
    activations: AtomicU32,
    /// 按间隔进行的采集。拿着这把锁的才能换阶段。
    ticker: tokio::sync::Mutex<Option<Ticker>>,
}

/// 推动采集的任务共用的部分。它们不拿着 [`Inner`]：那里面是任务自己，互相拿着就谁也释放不了。
struct Shared {
    capturer: ScreenCapturer,
    live: Arc<LiveContext>,
    spool: Arc<RawSpool>,
    interaction: InteractionMonitor,
    power: PowerMonitor,
    system: SystemStateMonitor,
    heavy_work: HeavyWorkPolicy,
    /// 用户配置的截图间隔。
    interval: Mutex<Duration>,
    phase: Mutex<Phase>,
    state: watch::Sender<CaptureState>,
}

impl Coordinator {
    /// 读到电源状态才返回：用电池启动时，第一次采集不能按接电的来。此时还不采集。
    pub async fn new(options: CoordinatorOptions) -> Self {
        let CoordinatorOptions { sources, spool, sink, live, screen, rules, always_recognizes, warms_up_recognizer } =
            options;
        let CoordinatorSources { capture, counters, power, system } = sources;
        let power = PowerMonitor::start(power).await;
        let system = SystemStateMonitor::start(&*system);
        let heavy_work = HeavyWorkPolicy::new(power.watch());
        let heavy_work = if always_recognizes { heavy_work.always() } else { heavy_work };
        let interaction = InteractionMonitor::default();
        interaction.set_paused(true);

        let frontmost = capture.frontmost.clone();
        let may_recognize = heavy_work.clone();
        let capturer = ScreenCapturer::new(
            CaptureSettings::from(&screen),
            rules,
            capture,
            CaptureOutputs { spool: spool.clone(), sink, observer: Some(live.clone()) },
            CaptureConditions {
                power: power.watch(),
                gate: system.watch(),
                may_recognize: Arc::new(move || may_recognize.allows()),
            },
        );
        if warms_up_recognizer {
            capturer.warm_up_recognizer();
        }
        let shared = Arc::new(Shared {
            capturer,
            live,
            spool: spool.clone(),
            interaction,
            power,
            system,
            heavy_work,
            interval: Mutex::new(screen.interval),
            phase: Mutex::new(Phase::Idle),
            state: watch::Sender::default(),
        });
        shared.publish();

        let tasks = [tokio::spawn(follow_conditions(shared.clone())), tokio::spawn(purge_regularly(spool))];
        let inner = Arc::new(Inner {
            shared,
            counters,
            trigger: screen.trigger,
            wanted: Mutex::new(Phase::Idle),
            triggers: Mutex::default(),
            activations: AtomicU32::default(),
            ticker: tokio::sync::Mutex::default(),
        });
        let activated = Arc::downgrade(&inner);
        let activations = frontmost.on_activation(Arc::new(move |app| {
            if let Some(inner) = activated.upgrade() {
                inner.app_activated(app.pid);
            }
        }));
        Self { inner, _activations: activations, _tasks: tasks.map(AbortOnDropHandle::new) }
    }

    /// 开始记录，或从暂停恢复。已经在记录时什么都不做。
    pub async fn start(&self) {
        self.switch_to(Phase::Recording).await;
    }

    /// 用户暂停。还没有开始过时也一样：此后留下的是"用户暂停"，不是一段空白。
    pub async fn pause(&self) {
        self.switch_to(Phase::Paused).await;
    }

    /// 停止，并且不再开始。退出之前调用；采到的内容没有去处时也调用。可以重复调用。
    ///
    /// 已经截到的先交给下游；正在截的作废。
    pub async fn stop(&self) {
        self.switch_to(Phase::Stopped).await;
    }

    /// 只在变化时通知。
    pub fn state(&self) -> watch::Receiver<CaptureState> {
        self.inner.shared.state.subscribe()
    }

    /// 从建立时算起的计数。`pending_recognitions` 在发件箱里，不在这里。
    pub fn metrics(&self) -> pb::CaptureMetrics {
        self.inner.shared.metrics()
    }

    /// 现在能不能识别文字。事后识别与采集时的识别用同一个判断。
    pub fn heavy_work(&self) -> HeavyWorkPolicy {
        self.inner.shared.heavy_work.clone()
    }

    /// 删除一段时间的原始画面，返回删掉的文件数。任何阶段都可以调用。
    ///
    /// 返回时，这之前截到的批次要么已经交给下游，要么作废：接着删除发件箱与 Hub 上的，不会漏掉还在路上的。
    pub async fn erase(&self, from: Timestamp, to: Timestamp) -> Result<u32, SpoolError> {
        let shared = self.inner.shared.clone();
        let erased = finish(async move {
            let erased = shared.capturer.erase(from, to).await;
            // 内存里留着的画面也可能属于这段时间。
            shared.live.forget();
            erased
        });
        erased.await.unwrap_or_else(|| Err(std::io::Error::other("erasing ended abnormally").into()))
    }

    /// 换截图的间隔、尺寸与排除规则，立即生效。触发方式与编码质量在下次启动时生效。
    pub fn apply(&self, screen: &ScreenConfiguration, rules: ExclusionRules) {
        let shared = &self.inner.shared;
        // 先给采集换：反过来的话，它按旧规则截的画面可能在实时上下文清空之后才交过去。
        shared.capturer.apply(CaptureSettings::from(screen), rules.clone());
        shared.live.set_rules(rules);
        *shared.interval.lock().unwrap() = screen.interval;
        if let Some(triggers) = &*self.inner.triggers.lock().unwrap()
            && let Err(error) = triggers.set_config(TriggerConfig::with_interval(screen.interval))
        {
            tracing::error!(%error, "the capture interval was not applied to the triggers");
        }
    }

    async fn switch_to(&self, phase: Phase) {
        self.inner.want(phase);
        let inner = self.inner.clone();
        finish(async move { inner.switch().await }).await;
    }
}

/// 另起一个任务做完：要求的一方中途走开（界面的请求断了），也不停在一半。
async fn finish<T: Send + 'static>(work: impl Future<Output = T> + Send + 'static) -> Option<T> {
    let result = tokio::spawn(work).await;
    if result.is_err() {
        tracing::error!("an operation on the recording ended abnormally");
    }
    result.ok()
}

// MARK: 阶段

impl Inner {
    fn want(&self, phase: Phase) {
        let mut wanted = self.wanted.lock().unwrap();
        if *wanted != Phase::Stopped {
            *wanted = phase;
        }
    }

    /// 进入最后一次要求的阶段。等着的几次一起到时，后面的发现已经在那个阶段，什么都不做。
    async fn switch(&self) {
        let mut ticker = self.ticker.lock().await;
        let wanted = *self.wanted.lock().unwrap();
        if wanted == *self.shared.phase.lock().unwrap() {
            return;
        }
        match wanted {
            Phase::Idle => {}
            Phase::Recording => self.record(&mut ticker).await,
            Phase::Paused => self.pause(&mut ticker).await,
            Phase::Stopped => self.stop(&mut ticker).await,
        }
    }

    async fn record(&self, ticker: &mut Option<Ticker>) {
        // 等占位真的停下再解除暂停：正在进行的那一次之后会变成真的截图，与下面开始的第一次交错。
        stop_ticker(ticker).await;
        let shared = &self.shared;
        shared.capturer.set_paused(false).await;
        shared.live.set_background_active(true);
        shared.interaction.set_paused(false);
        shared.enter(Phase::Recording);
        if self.trigger == CaptureTrigger::Timer || !self.run_triggers() {
            *ticker = Some(Ticker::start(shared.clone()));
        }
    }

    async fn pause(&self, ticker: &mut Option<Ticker>) {
        self.leave_recording(Phase::Paused);
        self.shared.capturer.set_paused(true).await;
        stop_ticker(ticker).await;
        *ticker = Some(Ticker::start(self.shared.clone()));
    }

    async fn stop(&self, ticker: &mut Option<Ticker>) {
        self.leave_recording(Phase::Stopped);
        // 等已经截到的批次时不再截新的。
        let last_capture = ticker.take().map(Ticker::finish);
        if timeout(DELIVERY_LIMIT, self.shared.capturer.flush()).await.is_err() {
            tracing::warn!("some captures were not processed before stopping and are lost");
        }
        self.shared.capturer.stop().await;
        if let Some(last_capture) = last_capture {
            let _ = last_capture.await;
        }
        let triggers = self.triggers.lock().unwrap().take();
        if let Some(triggers) = triggers {
            triggers.stop().await;
        }
    }

    /// 从这里起不再有由操作触发的采集，截到的画面也不再留给助手。进行中的采集由采集侧作废。
    fn leave_recording(&self, phase: Phase) {
        if let Some(triggers) = &*self.triggers.lock().unwrap() {
            triggers.set_paused(true);
        }
        self.shared.interaction.set_paused(true);
        self.shared.live.set_background_active(false);
        self.shared.enter(phase);
    }

    /// 由用户的操作触发采集。做不到时返回 `false`。
    fn run_triggers(&self) -> bool {
        let mut triggers = self.triggers.lock().unwrap();
        if let Some(triggers) = &*triggers {
            triggers.set_paused(false);
            return true;
        }
        let shared = self.shared.clone();
        let capture: CaptureHandler = Arc::new(move |request| {
            let shared = shared.clone();
            async move { shared.capture(request).await }.boxed()
        });
        let config = TriggerConfig::with_interval(*self.shared.interval.lock().unwrap());
        let (power, gate) = (self.shared.power.watch(), self.shared.system.watch());
        match TriggerLoop::spawn(config, TriggerInputs { counters: self.counters.clone(), power, gate }, capture, None)
        {
            Ok(started) => *triggers = Some(started),
            Err(error) => tracing::error!(%error, "input cannot trigger captures; capturing at the interval instead"),
        }
        triggers.is_some()
    }

    fn app_activated(&self, pid: u32) {
        self.shared.interaction.app_activated(pid);
        let notice = self.activations.fetch_add(1, Ordering::Relaxed);
        if let Some(triggers) = &*self.triggers.lock().unwrap() {
            triggers.app_activated(pid);
            // 同一个应用再通知一次，是它换了窗口（Windows 上）。通知里没有窗口的编号，而触发只看它变没变：每次给一个新的。
            triggers.focused_window_changed(Some(notice), pid);
        }
    }
}

// MARK: 按间隔采集

/// 用户暂停时也用它：那时的每一次只留下占位。
struct Ticker {
    stop: oneshot::Sender<()>,
    task: AbortOnDropHandle<()>,
}

impl Ticker {
    /// 立即采第一次。
    fn start(shared: Arc<Shared>) -> Self {
        let (stop, mut stopped) = oneshot::channel();
        let task = tokio::spawn(async move {
            loop {
                let request = CaptureRequest { trigger: TriggerKind::Timer.into(), pointer_locations: Vec::new() };
                // 一次意外不能让之后的都停掉。
                if AssertUnwindSafe(shared.capture(request)).catch_unwind().await.is_err() {
                    tracing::error!("a capture ended abnormally");
                }
                tokio::select! {
                    _ = &mut stopped => return,
                    () = sleep(shared.tick_interval()) => {}
                }
            }
        });
        Self { stop, task: AbortOnDropHandle::new(task) }
    }

    /// 不再开始下一次。返回的任务在进行中的那一次做完时结束，采集中的意外已经在里面处理。
    fn finish(self) -> AbortOnDropHandle<()> {
        drop(self.stop);
        self.task
    }
}

/// 返回时没有还在进行的采集。
async fn stop_ticker(ticker: &mut Option<Ticker>) {
    if let Some(ticker) = ticker.take() {
        let _ = ticker.finish().await;
    }
}

// MARK: 共用的部分

impl Shared {
    async fn capture(&self, request: CaptureRequest) -> CaptureFeedback {
        let outcome = self.capturer.capture(request).await;
        self.publish();
        outcome.feedback()
    }

    fn enter(&self, phase: Phase) {
        *self.phase.lock().unwrap() = phase;
        tracing::info!(?phase, "recording changed");
        self.publish();
    }

    /// 停在不采集的档位时，仍按配置的间隔看它变了没有。
    ///
    /// 占位不随省电档拉长：Hub 把相隔超过两分钟的当作没有数据，间隔配成一分钟时，拉长之后"用户暂停"就断开了。
    fn tick_interval(&self) -> Duration {
        let configured = *self.interval.lock().unwrap();
        match *self.phase.lock().unwrap() {
            Phase::Recording => self.power.profile().interval(configured).unwrap_or(configured),
            Phase::Idle | Phase::Paused | Phase::Stopped => configured,
        }
    }

    /// 在发布的锁里算：几处同时发布时，后发布的一定是按更新的情况算出来的。
    fn publish(&self) {
        self.state.send_if_modified(|current| {
            let state = self.current_state();
            let changed = *current != state;
            *current = state;
            changed
        });
    }

    fn current_state(&self) -> CaptureState {
        let CaptureStats { permission_denied, consecutive_failures, last_error, .. } = self.capturer.stats();
        let phase = *self.phase.lock().unwrap();
        let state = match phase {
            // 缺少权限时也是"暂停"：先说缺权限的话，用户看不出自己暂停过，也没有办法继续。
            Phase::Idle | Phase::Paused | Phase::Stopped => pb::RecordingState::Paused,
            Phase::Recording if permission_denied => pb::RecordingState::PermissionMissing,
            Phase::Recording if consecutive_failures >= FAILING_AFTER => pb::RecordingState::Failing,
            Phase::Recording => pb::RecordingState::Running,
        };
        let system_blocked = phase == Phase::Recording && self.system.is_blocked();
        CaptureState {
            recording: pb::Recording { state: state.into(), system_blocked, ..Default::default() },
            last_error: last_error.as_ref().map(category),
        }
    }

    fn metrics(&self) -> pb::CaptureMetrics {
        let stats = self.capturer.stats();
        let profile = self.power.profile();
        let is_recording = *self.phase.lock().unwrap() == Phase::Recording;
        let interval = profile.interval(*self.interval.lock().unwrap()).filter(|_| is_recording);
        pb::CaptureMetrics {
            captured: count(stats.captured),
            duplicates: count(stats.duplicates),
            skipped: count(stats.skipped),
            failures: count(stats.failures),
            displays: stats.displays.try_into().unwrap_or(i32::MAX),
            last_capture_time: stats.last_capture_at.map(timestamp).into(),
            last_error: stats.last_error.as_ref().map(category).unwrap_or_default(),
            focus_changes: count(self.interaction.focus_changes()),
            spool_bytes: count(self.spool.total_bytes()),
            power_profile: match profile {
                PowerProfile::Performance => pb::PowerProfile::Performance,
                PowerProfile::Balanced => pb::PowerProfile::Balanced,
                PowerProfile::Saver => pb::PowerProfile::Saver,
                PowerProfile::Paused => pb::PowerProfile::Paused,
            }
            .into(),
            interval_seconds: interval.map_or(0, |interval| interval.as_secs().try_into().unwrap_or(i32::MAX)),
            ..Default::default()
        }
    }
}

fn count(value: u64) -> i64 {
    value.try_into().unwrap_or(i64::MAX)
}

/// 界面与诊断里看到的错误类别。
fn category(error: &ScreenCaptureError) -> String {
    match error {
        ScreenCaptureError::PermissionDenied => "permissionDenied".into(),
        ScreenCaptureError::NoDisplay => "noDisplay".into(),
        ScreenCaptureError::Failed(code) => code.clone(),
    }
}

impl From<&ScreenConfiguration> for CaptureSettings {
    fn from(screen: &ScreenConfiguration) -> Self {
        Self { target_height: screen.target_height, recognition_height: screen.recognition_height }
    }
}

// MARK: 一直在运行的任务

/// 跟着系统状态与电源档位：不能采集时收尾，变化写进状态。
///
/// 不能采集期间没有采集请求，收尾靠不上下一次采集。
async fn follow_conditions(shared: Arc<Shared>) {
    let (mut gate, mut power) = (shared.system.watch(), shared.power.watch());
    let mut could_capture = true;
    loop {
        let opening = *gate.borrow_and_update();
        let can_capture = power.borrow_and_update().captures_screen() && opening.is_open(Instant::now());
        let is_recording = *shared.phase.lock().unwrap() == Phase::Recording;
        if could_capture && !can_capture && is_recording {
            shared.capturer.interrupt().await;
        }
        could_capture = can_capture;
        shared.publish();
        // 解锁之后过几秒才算恢复，到那一刻没有另外的通知。
        let opens_at = match opening {
            CaptureGate::OpenFrom(at) if at > Instant::now() => Some(at),
            CaptureGate::OpenFrom(_) | CaptureGate::Blocked => None,
        };
        let changed = tokio::select! {
            changed = gate.changed() => changed,
            changed = power.changed() => changed,
            () = sleep_until(opens_at.unwrap_or_else(Instant::now)), if opens_at.is_some() => Ok(()),
        };
        if changed.is_err() {
            return;
        }
    }
}

/// 不论是不是在记录：没有脱敏的画面到期就删除，不因为用户暂停了几天而一直留着。
async fn purge_regularly(spool: Arc<RawSpool>) {
    loop {
        let expired = spool.clone();
        if spawn_blocking(move || expired.writer().purge()).await.is_err() {
            tracing::error!("purging the raw spool ended abnormally");
        }
        sleep(PURGE_INTERVAL).await;
    }
}
