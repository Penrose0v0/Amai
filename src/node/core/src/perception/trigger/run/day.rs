//! 一整天（虚拟时间）的触发与调度，与 macOS 上一直在用的 Swift 版逐次对照。
//!
//! 一天的操作由固定的种子生成：打字、滚动、点击、换应用与窗口，中间夹着离开；另有几条独立的线随时改变档位、锁屏、暂停
//! 与截图间隔；采集有快有慢，偶尔卡住。期望值是用同一份脚本驱动 Swift 版 `CaptureTriggerLoop.step()` 得到的输出，
//! 请求的时刻、原因与位置全部进哈希。

use super::super::fixtures::{BeatCounters, Input, ManualTime, Random};
use super::*;

const DAY: u64 = 86_400_000;
const GRID: u64 = 100;

enum Control {
    Mouse(u64, u64),
    Activate(u32),
    Focus(Option<u32>, u32),
    Power(PowerProfile),
    Block,
    Open,
    Pause(bool),
    Interval(u64),
}

#[derive(Default)]
struct Script {
    inputs: Vec<(u64, Input)>,
    controls: Vec<(u64, Control)>,
}

impl Script {
    fn generate() -> Self {
        let mut script = Self::default();
        script.add_activity(Random(1));
        script.add_alternating(Random(2), 7_200_000, 1_200_000, |random| {
            let profiles = [PowerProfile::Balanced, PowerProfile::Saver, PowerProfile::Paused];
            let profile = profiles[random.below(3) as usize];
            [Control::Power(profile), Control::Power(PowerProfile::Performance)]
        });
        script.add_alternating(Random(3), 7_200_000, 1_800_000, |_| [Control::Block, Control::Open]);
        script.add_alternating(Random(4), 10_800_000, 900_000, |_| [Control::Pause(true), Control::Pause(false)]);
        let mut random = Random(5);
        let mut t = 0;
        while t < DAY {
            t += random.below(10_800_000);
            script.controls.push((t, Control::Interval([1, 5, 10, 20, 30, 60][random.below(6) as usize])));
        }
        script.controls.sort_by_key(|(at, _)| *at);
        script
    }

    fn add_activity(&mut self, mut random: Random) {
        let (mut t, mut pid, mut window) = (1000, 1, 0);
        while t < DAY {
            match random.below(100) {
                0..35 => {
                    let until = t + 1000 + random.below(90_000);
                    while t < until {
                        self.inputs.push((t, Input::Key));
                        t += 80 + random.below(320);
                    }
                }
                35..55 => {
                    self.controls.push((t, Control::Mouse(random.below(1000), random.below(1000))));
                    let until = t + 500 + random.below(20_000);
                    while t < until {
                        self.inputs.push((t, Input::Scroll));
                        t += 16 + random.below(40);
                    }
                }
                55..70 => {
                    let is_frantic = random.below(6) == 0;
                    for _ in 0..=if is_frantic { 150 } else { random.below(10) } {
                        self.controls.push((t, Control::Mouse(random.below(1000), random.below(1000))));
                        let button = if random.below(8) == 0 { Input::RightClick } else { Input::LeftClick };
                        self.inputs.push((t, button));
                        t += 300 + random.below(if is_frantic { 1000 } else { 3000 });
                    }
                }
                70..85 => {
                    for _ in 0..=random.below(4) {
                        if random.below(3) == 0 {
                            window = random.below(5) as u32;
                        } else {
                            pid = 1 + random.below(8) as u32;
                            self.controls.push((t, Control::Activate(pid)));
                        }
                        self.controls.push((t, Control::Focus((window > 0).then_some(window), pid)));
                        t += 100 + random.below(2000);
                    }
                }
                _ => t += 5000 + random.below(600_000),
            }
            t += random.below(4000);
        }
    }

    /// 隔一段时间开始，再持续一段时间。
    fn add_alternating(
        &mut self,
        mut random: Random,
        gap: u64,
        length: u64,
        pair: impl Fn(&mut Random) -> [Control; 2],
    ) {
        let mut t = 0;
        while t < DAY {
            t += random.below(gap);
            let [begin, end] = pair(&mut random);
            self.controls.push((t, begin));
            t += random.below(length);
            self.controls.push((t, end));
        }
    }
}

/// FNV-1a。
fn add_to_hash(hash: &mut u64, text: &str) {
    for byte in text.bytes() {
        *hash = (*hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01B3);
    }
}

#[test]
fn a_whole_day_matches_the_swift_implementation_and_keeps_its_state_bounded() {
    let Script { inputs, controls } = Script::generate();
    assert_eq!((inputs.len(), controls.len()), (160_750, 5938), "the same script");

    let time = ManualTime::new();
    let counters = Arc::new(BeatCounters::new(&time));
    counters.extend(inputs);
    let power = watch::Sender::new(PowerProfile::Performance);
    let gate = watch::Sender::new(CaptureGate::OpenFrom(time.at(0)));
    let inputs = TriggerInputs { counters: counters.clone(), power: power.subscribe(), gate: gate.subscribe() };
    let mut driver = Driver::new(TriggerConfig::default(), inputs, false).unwrap();

    let mut controls = controls.into_iter().peekable();
    let mut random = Random(6);
    let mut finish_at = None;
    let mut hash = 0xCBF2_9CE4_8422_2325;
    for t in (0..=DAY).step_by(GRID as usize) {
        let now = time.set(t);
        if finish_at.is_some_and(|at| at <= t) {
            driver.capture_finished(CaptureFeedback::Captured, now);
            finish_at = None;
        }
        while let Some((_, control)) = controls.next_if(|(at, _)| *at <= t) {
            match control {
                Control::Mouse(x, y) => counters.move_mouse(x as f64, y as f64),
                Control::Activate(pid) => driver.app_activated(pid, now),
                Control::Focus(window, pid) => driver.focused_window_changed(window, pid, now),
                Control::Power(profile) => drop(power.send_replace(profile)),
                Control::Block => drop(gate.send_replace(CaptureGate::Blocked)),
                Control::Open => drop(gate.send_replace(CaptureGate::OpenFrom(time.at(t + 5000)))),
                Control::Pause(paused) => driver.set_paused(paused, now),
                Control::Interval(seconds) => {
                    driver.set_config(TriggerConfig::with_interval(Duration::from_secs(seconds))).unwrap();
                }
            }
        }
        let action = driver.step(now);
        assert!(driver.scheduler.is_bounded());
        let Some(Action::Capture(CaptureRequest { trigger, pointer_locations })) = action else { continue };
        let locations: Vec<String> = pointer_locations.iter().map(|at| format!("{},{}", at.x, at.y)).collect();
        let detail = trigger.detail.as_deref().unwrap_or("-");
        add_to_hash(&mut hash, &format!("{t} {} {detail} {}\n", trigger.kind.as_str(), locations.join(";")));
        let duration = match random.below(1000) {
            0 => 45_000,
            1..20 => 3000,
            _ => 50 + random.below(600),
        };
        finish_at = Some(t + duration);
    }

    let stats = driver.stats();
    let requests = [
        (TriggerKind::Timer, 1568),
        (TriggerKind::AppSwitch, 172),
        (TriggerKind::WindowFocus, 55),
        (TriggerKind::Click, 1467),
        (TriggerKind::TypingPause, 1514),
        (TriggerKind::ScrollStop, 415),
    ];
    let signals = [
        (TriggerKind::AppSwitch, 203),
        (TriggerKind::WindowFocus, 89),
        (TriggerKind::Click, 2703),
        (TriggerKind::TypingPause, 1546),
        (TriggerKind::ScrollStop, 428),
    ];
    assert_eq!(stats.scheduler.requests, HashMap::from(requests));
    assert_eq!(stats.signals, HashMap::from(signals));
    let SchedulerStats { received, merged, dropped, rate_limited, .. } = stats.scheduler;
    assert_eq!((received, merged, dropped, rate_limited), (4969, 1345, 0, 247));
    assert_eq!((stats.stalled_captures, counters.reads()), (6, 591_853));
    assert_eq!(hash, 0xCC90_0D02_FE0F_F0AD, "every request at the same time, for the same reasons");
}
