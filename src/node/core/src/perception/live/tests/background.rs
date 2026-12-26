//! 与真正的后台采集接在一起：它截到的画面助手直接就能用。

use std::sync::Arc;

use jiff::tz::TimeZone;
use tempfile::TempDir;
use tokio::sync::watch;
use tokio::time::Instant;

use super::super::ScreenScope::Desktop;
use super::super::fixtures::*;
use super::super::{LiveContext, LiveSources, TargetApp};
use crate::capture::TriggerKind;
use crate::clock::ManualClock;
use crate::geometry::Rect;
use crate::perception::capturer::fixtures::{Desk, DeskCodec, Step, vault};
use crate::perception::capturer::{
    CaptureConditions, CaptureOutcome, CaptureOutputs, CaptureSettings, CaptureSources, ScreenCapturer,
};
use crate::perception::extraction::fixtures::RecordingSink;
use crate::perception::power::PowerProfile;
use crate::perception::privacy::{ExcludedApps, ExclusionRules};
use crate::perception::spool::fixtures::PlainCodec;
use crate::perception::spool::{RawSpool, SpoolSettings};
use crate::perception::system_state::CaptureGate;
use crate::perception::trigger::CaptureRequest;
use crate::perception::windows::fixtures::{SECRET, VAULT};

#[tokio::test(start_paused = true)]
async fn the_screen_the_background_captured_is_ready_for_the_assistant() {
    let desk = Desk::new();
    desk.change(|scene| scene.windows.push(vault(9, Rect::new(500.0, 300.0, 400.0, 400.0))));
    let rules = ExclusionRules::new(ExcludedApps::new([VAULT], []), Vec::new(), true, [""; 0]);
    let clock = Arc::new(ManualClock::new("2026-12-26T08:00:00Z".parse().unwrap()));
    let status = Arc::new(FakeStatus::default());
    let sources = desk.sources(Arc::new(FakeRecognizer::default()), clock.clone());
    let CaptureSources { screen, windows, accessibility, recognizer, secure_input, .. } = sources.clone();
    let selection = Arc::new(FakeSelection::default());
    let live_sources = LiveSources {
        screen,
        windows,
        accessibility,
        recognizer,
        selection,
        secure_input,
        permissions: status,
        clock: clock.clone(),
    };
    let target = Arc::new(TargetApp::follow(&desk, OWN_PID));
    let live = Arc::new(LiveContext::new(live_sources, target, rules.clone()));
    live.set_background_active(true);

    let folder = TempDir::new().unwrap();
    let codec = Arc::new(DeskCodec { desk: desk.clone(), plain: PlainCodec::default() });
    let spool = RawSpool::open(folder.path().into(), SpoolSettings::default(), codec, clock, TimeZone::UTC).unwrap();
    let outputs = CaptureOutputs {
        spool: Arc::new(spool),
        sink: Arc::new(RecordingSink::default()),
        observer: Some(live.clone()),
    };
    let (_power, power) = watch::channel(PowerProfile::Performance);
    let (_gate, gate) = watch::channel(CaptureGate::OpenFrom(Instant::now()));
    let conditions = CaptureConditions { power, gate, may_recognize: Arc::new(|| true) };
    let settings = CaptureSettings { target_height: 800, recognition_height: 800 };
    let capturer = ScreenCapturer::new(settings, rules, sources, outputs, conditions);

    let request = CaptureRequest { trigger: TriggerKind::Timer.into(), pointer_locations: Vec::new() };
    assert!(matches!(capturer.capture(request).await, CaptureOutcome::Captured(_)));
    let shot = live.screen(Desktop, MAX_AGE, 1080).await.unwrap();
    assert_eq!((shot.reused_background_frame, desk.count(Step::Screenshot)), (true, 1));
    assert_eq!(count_near(&decode(&shot.jpeg), SECRET), 0);
    let states = live.recent_states().await;
    let [state] = &states[..] else { panic!("{} states", states.len()) };
    assert_eq!((state.app_name.as_deref(), state.window_title.as_deref()), (Some("Editor"), Some("Untitled")));
    assert_eq!(state.text, "public text");

    // 后台暂停之后，它截的那一张不能再当作现在的。
    capturer.set_paused(true).await;
    assert!(!live.screen(Desktop, MAX_AGE, 1080).await.unwrap().reused_background_frame);
}
