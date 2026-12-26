//! 用户操作之后补看几眼画面。

use std::time::Duration;

use tokio::time::Instant;

use crate::capture::TriggerKind;

/// 操作之后的那次采集截到的往往还不是最终的样子：页面仍在加载，回复还在一段段出现，而这时没有新的输入，也就没有别的信号。
///
/// 只盯操作之后的一小段：间隔逐次加倍，到了定时兜底的间隔就不再看，兜底本来就会采。一直在变的画面（视频）因此不会变成
/// 高频采集，没有人在用时也没有额外的开销。间隔有待用真实使用标定。
#[derive(Debug, Default)]
pub(super) struct LookCadence {
    /// 下一次看的时刻，与它距上一次的间隔。
    next: Option<(Instant, Duration)>,
}

impl LookCadence {
    const FIRST: Duration = Duration::from_secs(3);

    /// 采过了一次。由操作引起的重新开始；定时的、因为看出变化而采的，接着原来的节奏。
    pub fn captured(&mut self, kind: TriggerKind, now: Instant) {
        if !matches!(kind, TriggerKind::Timer | TriggerKind::VisualChange) {
            self.next = Some((now + Self::FIRST, Self::FIRST));
        }
    }

    pub fn next(&self) -> Option<Instant> {
        self.next.map(|(at, _)| at)
    }

    /// 到时间了就看一次，并排好下一次。
    pub fn take(&mut self, now: Instant, fallback_interval: Duration) -> bool {
        let Some((_, interval)) = self.next.filter(|(at, _)| now >= *at) else { return false };
        let interval = interval * 2;
        self.next = (interval < fallback_interval).then_some((now + interval, interval));
        true
    }

    pub fn cancel(&mut self) {
        self.next = None;
    }
}

#[cfg(test)]
mod tests {
    use super::super::fixtures::{ManualTime, ms};
    use super::*;

    fn looks(cadence: &mut LookCadence, time: &ManualTime, until: u64, fallback: u64) -> Vec<u64> {
        (0..=until).step_by(100).filter(|at| cadence.take(time.at(*at), ms(fallback))).collect()
    }

    #[test]
    fn looks_follow_activity_and_thin_out_up_to_the_fallback_interval() {
        let time = ManualTime::new();
        let mut cadence = LookCadence::default();
        assert_eq!(looks(&mut cadence, &time, 100_000, 10_000), [0; 0], "nobody has done anything yet");
        cadence.captured(TriggerKind::Click, time.at(0));
        assert_eq!(looks(&mut cadence, &time, 100_000, 10_000), [3000, 9000]);
        cadence.captured(TriggerKind::AppSwitch, time.at(0));
        assert_eq!(looks(&mut cadence, &time, 600_000, 60_000), [3000, 9000, 21_000, 45_000, 93_000]);
        // 兜底本来就采得更密：不用看。
        cadence.captured(TriggerKind::Click, time.at(0));
        assert_eq!(looks(&mut cadence, &time, 100_000, 5000), [3000]);
    }

    #[test]
    fn only_activity_starts_over() {
        let time = ManualTime::new();
        let mut cadence = LookCadence::default();
        for kind in [TriggerKind::Timer, TriggerKind::VisualChange] {
            cadence.captured(kind, time.at(0));
            assert_eq!(cadence.next(), None);
        }
        cadence.captured(TriggerKind::TypingPause, time.at(0));
        cadence.cancel();
        assert_eq!(cadence.next(), None);
    }
}
