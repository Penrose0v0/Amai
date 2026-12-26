//! 把记忆导出成这台设备上的文件：Hub 渲染，这里落盘（amai/v1/export.proto）。
//!
//! 导出的文件夹是用户自己的：里面可能有他们改过的文件，也可能本来就有同名的文件。没有得到同意，一个字节都不覆盖。

mod json;
mod markdown;
mod path;

use std::io;
use std::path::{Path, PathBuf};

use amai_contract::hub;
use connectrpc::ConnectError;
use futures::future::BoxFuture;
use futures::stream::BoxStream;
use sha2::{Digest, Sha256};

use crate::instance::Os;

pub use json::export_json;
pub use markdown::export_markdown;

pub type MarkdownStream = BoxStream<'static, Result<hub::ExportMarkdownResponse, ConnectError>>;
pub type JsonStream = BoxStream<'static, Result<hub::ExportJSONResponse, ConnectError>>;

/// Hub 的 `ExportService`。
pub trait ExportHub: Send + Sync + 'static {
    fn markdown(&self, request: hub::ExportMarkdownRequest)
    -> BoxFuture<'static, Result<MarkdownStream, ConnectError>>;
    fn confirm(&self, request: hub::ConfirmMarkdownExportRequest) -> BoxFuture<'static, Result<(), ConnectError>>;
    fn json(&self) -> BoxFuture<'static, Result<JsonStream, ConnectError>>;
}

#[derive(Debug, thiserror::Error)]
pub enum ExportError {
    #[error(transparent)]
    Hub(#[from] ConnectError),
    /// Hub 的答复不符合契约。没有写任何文件。
    #[error("malformed export: {0}")]
    Malformed(&'static str),
    /// 没能另存用户的版本，所以也没有替换原来的文件。
    #[error("the user's version of {path} could not be saved: {}", .source.kind())]
    UserCopy { path: String, source: io::Error },
    #[error("the export could not be written: {}", .0.kind())]
    Io(#[from] io::Error),
}

/// 导出文件夹里的一个文件（相对路径，以 "/" 分隔）。写法不对或会落到文件夹之外时为 `None`。
pub fn file_in(folder: &Path, path: &str) -> Option<PathBuf> {
    path::is_safe(path, Os::CURRENT).then(|| path::within(folder, path))
}

fn sha256_hex(data: &[u8]) -> String {
    hex::encode(Sha256::digest(data))
}

/// 在允许阻塞的线程上读写文件。
async fn on_disk<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> io::Result<T> {
    tokio::task::spawn_blocking(work).await.map_err(io::Error::other)
}

#[cfg(test)]
pub(crate) mod tests;
