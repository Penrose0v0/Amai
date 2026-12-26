//! 用户活动的计数：换过多少次应用。

use std::sync::Mutex;

/// 只有次数。换到了哪个应用不在这里留下：采集会记下它看到的应用，而被排除的应用不该有任何记录。
#[derive(Debug, Default)]
pub struct InteractionMonitor(Mutex<State>);

#[derive(Debug, Default)]
struct State {
    paused: bool,
    active_pid: Option<u32>,
    focus_changes: u64,
}

impl InteractionMonitor {
    /// 暂停期间的切换不计数，恢复之后也不补。
    pub fn set_paused(&self, paused: bool) {
        self.0.lock().unwrap().paused = paused;
    }

    /// 前台应用的通知。平台对同一个进程重复通知（Windows 上同一个应用换窗口也会通知）时只算一次。
    pub fn app_activated(&self, pid: u32) {
        let mut state = self.0.lock().unwrap();
        let is_change = state.active_pid.replace(pid) != Some(pid);
        if is_change && !state.paused {
            state.focus_changes += 1;
        }
    }

    pub fn focus_changes(&self) -> u64 {
        self.0.lock().unwrap().focus_changes
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn switches_are_counted_once_and_not_while_paused() {
        let monitor = InteractionMonitor::default();
        for pid in [1, 1, 2, 1] {
            monitor.app_activated(pid);
        }
        assert_eq!(monitor.focus_changes(), 3);
        monitor.set_paused(true);
        monitor.app_activated(2);
        monitor.app_activated(3);
        monitor.set_paused(false);
        // 恢复时前台还是暂停期间换到的那个应用：不是新的切换。
        monitor.app_activated(3);
        assert_eq!(monitor.focus_changes(), 3);
        monitor.app_activated(1);
        assert_eq!(monitor.focus_changes(), 4);
    }
}
