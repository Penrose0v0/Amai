//! 一次操作的取消与收尾。

use std::sync::Arc;

use tokio::sync::OwnedMutexGuard;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

/// 操作随时可以放下（丢弃它的 future）：到时、被取消、断线。只有真正的输入不能半途放下——按下的键要松开，让开的窗口
/// 要回来——这些部分经 [`finish`](Self::finish) 做，放下之后也会做完，[`settled`](Self::settled) 等它们。
#[derive(Clone)]
pub(super) struct Scope {
    pub cancel: CancellationToken,
    parts: TaskTracker,
    /// 读屏幕与输入一次只做一件：直到收尾也做完，才轮到下一件。
    _turn: Option<Arc<OwnedMutexGuard<()>>>,
}

impl Scope {
    pub fn new(cancel: CancellationToken) -> Self {
        Self { cancel, parts: TaskTracker::new(), _turn: None }
    }

    pub fn with_turn(&self, turn: OwnedMutexGuard<()>) -> Self {
        Self { _turn: Some(Arc::new(turn)), ..self.clone() }
    }

    /// 开始之后一定做完。`work` panic 时为 `None`。
    pub async fn finish<T: Send + 'static>(&self, work: impl Future<Output = T> + Send + 'static) -> Option<T> {
        let scope = self.clone();
        let work = async move {
            let result = work.await;
            drop(scope);
            result
        };
        self.parts.spawn(work).await.ok()
    }

    /// 放下的部分都做完了。
    pub async fn settled(&self) {
        self.parts.close();
        self.parts.wait().await;
    }
}
