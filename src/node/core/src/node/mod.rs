//! 组合根：一台设备上的 Node 由哪些部分组成、按什么顺序启停，以及它对界面与外壳给出的状态。

use std::sync::{Arc, OnceLock};

use connectrpc::ConnectError;

pub mod assistant;
pub mod changes;
pub mod connection;
mod hub_link;
pub mod recording;
pub mod sealing;
pub mod settings;
pub mod shell;
pub mod status;

/// 启动之后才有的部分（采集、发件箱）。
///
/// 界面的服务在启动之前就建立好；这些部分没能启动时，记忆、设置与设备照常可用，只有用到它们的操作报错。
pub struct Started<T: ?Sized>(Arc<OnceLock<Arc<T>>>);

impl<T: ?Sized> Started<T> {
    /// 启动好了。只有第一次有效：一次运行里不会启动两次。
    pub fn set(&self, part: Arc<T>) {
        let _ = self.0.set(part);
    }

    pub fn get(&self) -> Result<Arc<T>, ConnectError> {
        self.0.get().cloned().ok_or_else(|| ConnectError::failed_precondition("this part of the node has not started"))
    }
}

impl<T: ?Sized> Clone for Started<T> {
    fn clone(&self) -> Self {
        Self(self.0.clone())
    }
}

impl<T: ?Sized> Default for Started<T> {
    fn default() -> Self {
        Self(Arc::default())
    }
}
