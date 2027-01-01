//! 系统的对话框：请用户确认、选文件夹、说明什么没有做成。

#[cfg(target_os = "macos")]
#[path = "dialogs/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "dialogs/windows.rs"]
mod system;

use std::path::PathBuf;

use tokio::sync::oneshot;

/// 一个可以拒绝的问题。
#[derive(Clone, Debug)]
pub(crate) struct Question {
    pub title: String,
    pub detail: String,
    pub accept: String,
    pub cancel: String,
}

/// 关掉对话框算作取消。
pub(crate) async fn confirm(question: Question) -> bool {
    let (reply, answer) = oneshot::channel();
    system::confirm(question, reply);
    answer.await.unwrap_or(false)
}

/// 说一件没有做成的事。立即返回，可以在任意线程上调用。
pub(crate) fn report(title: &str, detail: &str) {
    system::report(title.to_owned(), detail.to_owned());
}

/// 说一件事，用户关掉之后才返回。在主线程上调用，应用起来之前也可以用。
pub(crate) fn tell(title: &str, detail: &str) {
    system::tell(title, detail);
}

/// 用户取消时为 `None`。
pub(crate) async fn choose_folder() -> Option<PathBuf> {
    let (reply, folder) = oneshot::channel();
    system::choose_folder(reply);
    folder.await.ok()?
}
