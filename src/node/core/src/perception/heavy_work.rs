//! 现在能不能做重活：事后识别文字、读完积压的原始缓冲。

use tokio::sync::watch;

use super::power::PowerProfile;

/// 用电池且电量不多、低电量模式或过热时推迟重活，接电之后追赶。
///
/// 每次询问都看当前的档位：重活一批接一批，档位随时会变。
#[derive(Clone)]
pub struct HeavyWorkPolicy {
    power: watch::Receiver<PowerProfile>,
    always: bool,
}

impl HeavyWorkPolicy {
    pub fn new(power: watch::Receiver<PowerProfile>) -> Self {
        Self { power, always: false }
    }

    /// 不看电源：发布前的隔离验证要在任何一台机器上得到同样的结果。
    pub fn always(self) -> Self {
        Self { always: true, ..self }
    }

    pub fn allows(&self) -> bool {
        self.always || *self.power.borrow() <= PowerProfile::Balanced
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn heavy_work_waits_for_a_profile_that_is_not_saving_power() {
        let (power, profile) = watch::channel(PowerProfile::Performance);
        let policy = HeavyWorkPolicy::new(profile);
        let always = policy.clone().always();
        for (profile, allowed) in [
            (PowerProfile::Performance, true),
            (PowerProfile::Saver, false),
            (PowerProfile::Paused, false),
            (PowerProfile::Balanced, true),
        ] {
            power.send_replace(profile);
            assert_eq!(policy.allows(), allowed, "{profile:?}");
            assert!(always.allows());
        }
    }
}
