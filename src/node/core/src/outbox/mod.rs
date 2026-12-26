//! 发件箱：封装好的批次先落盘，再可靠地交给 Hub（ADR-0021）。
//!
//! ```text
//! SealedBatch / RecognitionCompletion
//!        │ IngestPipeline（有界队列，按到达的先后写）
//!        ▼
//!     Outbox（SQLite + 图像文件）──► Uploader ──► IngestTransport ──► Hub
//!        ▲                                          结论、墓碑 │
//!        └──────────────────────────────────────────────────┘
//! ```
//!
//! - 只放**已封装**的内容（[`crate::sealed`]，ADR-0020）。落盘用契约的编码（[`crate::wire`]），上传时原样发出。
//! - 只依据 Hub 的结论删除记录；放弃的部分（容量、期限、用户删除）一律换成缺口声明，不静默丢弃。
//! - 用户删除过的时间段一直记着：在 Hub 上删完之前不发任何记录，之后落在其中的内容不再写入。
//! - 阻塞的数据库与文件操作都在阻塞线程池上执行。
//!
//! 集成只需要 [`IngestPipeline`]，以及一个到 Hub 的 [`IngestTransport`]（正式实现是 [`HubIngestTransport`]）。

mod deferred;
mod files;
mod records;
mod schema;
mod store;
#[cfg(test)]
mod tests;

use std::io;

use jiff::Timestamp;

pub use deferred::{DeferredRecognitionTask, RecognitionTarget};
pub use store::Limits;
use store::Outbox;

/// 一段设备时间，两端都包含。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TimeRange {
    start: Timestamp,
    end: Timestamp,
}

impl TimeRange {
    /// 两端的先后不限：颠倒的时间段 Hub 不收，而删不成的时间段会一直挡住上传。
    pub fn new(a: Timestamp, b: Timestamp) -> Self {
        Self { start: a.min(b), end: a.max(b) }
    }

    pub fn start(&self) -> Timestamp {
        self.start
    }

    pub fn end(&self) -> Timestamp {
        self.end
    }
}

/// 发件箱自己的故障（数据库或图像文件）。只有类别，不含路径与内容。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum OutboxError {
    /// SQLite 的扩展错误码。
    #[error("the outbox database failed (sqlite {0})")]
    Database(i32),
    #[error("an outbox file could not be used ({0})")]
    File(io::ErrorKind),
    /// 读出来的内容不是写进去的那种。
    #[error("the outbox holds a damaged record")]
    Damaged,
}

impl From<rusqlite::Error> for OutboxError {
    fn from(error: rusqlite::Error) -> Self {
        match error {
            rusqlite::Error::SqliteFailure(failure, _) => Self::Database(failure.extended_code),
            _ => Self::Damaged,
        }
    }
}

impl From<rusqlite::types::FromSqlError> for OutboxError {
    fn from(_: rusqlite::types::FromSqlError) -> Self {
        Self::Damaged
    }
}

impl From<io::Error> for OutboxError {
    fn from(error: io::Error) -> Self {
        Self::File(error.kind())
    }
}

/// 数据库里的时刻：1970 年起的秒数。与 Hub 的换算相同，"在不在删除的时间段里"两边的结论才一致。
fn unix_seconds(time: Timestamp) -> f64 {
    #[expect(clippy::cast_precision_loss, reason = "秒数远小于 2^53")]
    let seconds = time.as_second() as f64;
    seconds + f64::from(time.subsec_nanosecond()) / 1e9
}

fn from_unix_seconds(seconds: f64) -> Result<Timestamp, OutboxError> {
    let whole = seconds.floor();
    #[expect(clippy::cast_possible_truncation, reason = "超出范围时饱和，下一步的构造会拒绝")]
    let (whole, nanos) = (whole as i64, ((seconds - whole) * 1e9).round() as i32);
    // 舍入到整一秒时进位。
    let (whole, nanos) = if nanos >= 1_000_000_000 { (whole + 1, 0) } else { (whole, nanos) };
    Timestamp::new(whole, nanos).map_err(|_| OutboxError::Damaged)
}
