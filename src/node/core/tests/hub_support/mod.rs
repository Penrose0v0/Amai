//! Hub 连接的测试共用的部分。每个测试文件只用到其中一些。
#![allow(dead_code)]

pub mod tls;

use std::collections::HashMap;
use std::io::Write;
use std::sync::{Arc, Mutex};

use amai_node_core::hub::remote::PreferenceStore;
use amai_node_core::platform::{SecretStore, SecretStoreError, Subscription, SystemEvent, SystemEventSource};
use tracing_subscriber::fmt::MakeWriter;

type SecretItems = HashMap<(String, String), Vec<u8>>;

/// 只在内存里的凭据存储。
#[derive(Clone, Default)]
pub struct MemorySecrets(Arc<Mutex<SecretItems>>);

impl MemorySecrets {
    pub fn only(&self) -> Option<Vec<u8>> {
        let items = self.0.lock().unwrap();
        assert!(items.len() <= 1);
        items.values().next().cloned()
    }
}

impl SecretStore for MemorySecrets {
    fn get(&self, service: &str, account: &str) -> Result<Option<Vec<u8>>, SecretStoreError> {
        Ok(self.0.lock().unwrap().get(&(service.into(), account.into())).cloned())
    }

    fn set(&self, service: &str, account: &str, secret: &[u8]) -> Result<(), SecretStoreError> {
        self.0.lock().unwrap().insert((service.into(), account.into()), secret.into());
        Ok(())
    }

    fn delete(&self, service: &str, account: &str) -> Result<(), SecretStoreError> {
        self.0.lock().unwrap().remove(&(service.into(), account.into()));
        Ok(())
    }
}

#[derive(Clone, Default)]
pub struct MemoryPreferences(Arc<Mutex<HashMap<String, String>>>);

impl PreferenceStore for MemoryPreferences {
    fn string(&self, key: &str) -> Option<String> {
        self.0.lock().unwrap().get(key).cloned()
    }

    fn set_string(&self, key: &str, value: Option<&str>) {
        let mut values = self.0.lock().unwrap();
        match value {
            Some(value) => values.insert(key.into(), value.into()),
            None => values.remove(key),
        };
    }
}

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
