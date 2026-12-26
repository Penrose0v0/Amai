//! 用户正在用的那个应用。

use std::sync::Arc;

use tokio::sync::watch;

use crate::platform::{FrontmostApp, FrontmostAppSource, Subscription};

/// 最近一次被激活的、不是 Amai 自己的应用。
///
/// 助手面板或主窗口打开之后，系统报告的前台应用可能就是 Amai，而用户问的是之前那个：读焦点、读屏幕都以这里为准。
/// 与后台采集是否开着无关，从启动起一直跟着。
pub struct TargetApp {
    own_pid: u32,
    current: watch::Sender<Option<FrontmostApp>>,
    _activations: Subscription,
}

impl TargetApp {
    /// `own_pid`：本进程，它的激活一律忽略。
    pub fn follow(source: &dyn FrontmostAppSource, own_pid: u32) -> Self {
        let current = watch::Sender::new(None);
        let activated = current.clone();
        let activations = source.on_activation(Arc::new(move |app: FrontmostApp| {
            if app.pid != own_pid {
                activated.send_replace(Some(app));
            }
        }));
        // 先订阅再问现在是谁：反过来的话，两步之间的切换会漏掉。订阅已经给出结果时以它为准。
        if let Some(app) = source.frontmost_app().filter(|app| app.pid != own_pid) {
            current.send_if_modified(|current| {
                let is_first = current.is_none();
                current.get_or_insert(app);
                is_first
            });
        }
        Self { own_pid, current, _activations: activations }
    }

    pub fn current(&self) -> Option<FrontmostApp> {
        self.current.borrow().clone()
    }

    /// 是不是 Amai 自己。
    pub(in crate::perception) fn is_own(&self, pid: u32) -> bool {
        pid == self.own_pid
    }

    /// 每次激活都通知，包括同一个应用换了窗口（平台报告这种变化时）。
    pub fn watch(&self) -> watch::Receiver<Option<FrontmostApp>> {
        self.current.subscribe()
    }
}

#[cfg(test)]
mod tests {
    use super::super::fixtures::{FakeFrontmost, OWN_PID, app};
    use super::*;

    #[test]
    fn amai_itself_never_becomes_the_target() {
        let source = FakeFrontmost::new(Some(app("Editor", 7)));
        let target = TargetApp::follow(&*source, OWN_PID);
        let mut changes = target.watch();
        assert_eq!(target.current(), Some(app("Editor", 7)));
        // 助手面板或主窗口到了前台：还是之前的应用，也不通知。
        source.activate(app("Amai", OWN_PID));
        assert_eq!(target.current(), Some(app("Editor", 7)));
        assert!(!changes.has_changed().unwrap());
        source.activate(app("Browser", 8));
        assert_eq!(target.current(), Some(app("Browser", 8)));
        assert!(changes.has_changed().unwrap());
        changes.mark_unchanged();
        // 同一个应用换了窗口也算。
        source.activate(app("Browser", 8));
        assert!(changes.has_changed().unwrap());
    }

    #[test]
    fn starting_while_amai_is_in_front_waits_for_the_next_app() {
        let source = FakeFrontmost::new(Some(app("Amai", OWN_PID)));
        let target = TargetApp::follow(&*source, OWN_PID);
        assert_eq!(target.current(), None);
        source.activate(app("Editor", 7));
        assert_eq!(target.current(), Some(app("Editor", 7)));
        drop(target);
        assert_eq!(source.handlers(), 0);
    }
}
