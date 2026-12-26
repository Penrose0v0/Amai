//! Hub 连接的测试共用的部分。每个测试文件只用到其中一些。
#![allow(dead_code)]

pub mod tls;

use std::io::Write;
use std::sync::{Arc, Mutex};

use amai_node_core::platform::{Subscription, SystemEvent, SystemEventSource};
use tracing_subscriber::fmt::MakeWriter;

type Handler = Arc<dyn Fn(SystemEvent) + Send + Sync>;

/// 由测试发出的系统事件。
#[derive(Clone, Default)]
pub struct SystemEvents(Arc<Mutex<Vec<Handler>>>);

impl SystemEvents {
    pub fn send(&self, event: SystemEvent) {
        let handlers = self.0.lock().unwrap().clone();
        handlers.iter().for_each(|handler| handler(event));
    }
}

impl SystemEventSource for SystemEvents {
    fn subscribe(&self, handler: Handler) -> Subscription {
        self.0.lock().unwrap().push(handler);
        let handlers = self.0.clone();
        Subscription::new(move || handlers.lock().unwrap().clear())
    }
}

/// 收下当前线程的全部日志（包括依赖的，不分级别），用来核对里面没有秘密。
#[derive(Clone, Default)]
pub struct Logs(Arc<Mutex<Vec<u8>>>);

impl Logs {
    /// 到返回的守卫释放为止。测试用单线程的运行时，任务都在这个线程上。
    pub fn capture() -> (Self, tracing::subscriber::DefaultGuard) {
        let logs = Self::default();
        let subscriber = tracing_subscriber::fmt()
            .with_max_level(tracing::Level::TRACE)
            .with_ansi(false)
            .with_writer(logs.clone())
            .finish();
        (logs, tracing::subscriber::set_default(subscriber))
    }

    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.0.lock().unwrap()).into_owned()
    }
}

impl Write for Logs {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl<'a> MakeWriter<'a> for Logs {
    type Writer = Self;

    fn make_writer(&'a self) -> Self {
        self.clone()
    }
}
