//! 发件箱：数据库与图像文件，以及对它们的操作。方法都会阻塞。
//!
//! - 每条记录在一个事务里写入，带流内单调递增、不复用的序号。流标识存在数据库里：发件箱丢失或重建时换一个新的流。
//! - 超出上限时先去掉最旧记录的图像，再丢最旧的整条。每段被丢的序号由一条**缺口声明**占住，Hub 的水位因此能前进。
//!   用户删除时间段时同样以缺口占住序号，被删的批次不会再补传出去。
//! - 删除过的时间段（本机删除与 Hub 的墓碑）不过期：之后落在其中的批次与补写不再写入。
//!
//! 不另做加密：与原始缓冲一样依靠用户目录的权限与系统的磁盘加密。

use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use amai_contract::hub;
use buffa::{Message, MessageField};
use bytes::Bytes;
use jiff::Timestamp;
use rusqlite::{Connection, Transaction, TransactionBehavior, params};
use uuid::Uuid;

use super::files::{BlobFiles, hash_text};
use super::records::{self, ImageInfo, MAX_POSTPONEMENT, NewRecord, Reason, Record, RecordKind, Released};
use super::{OutboxError, TimeRange, deferred, from_unix_seconds, schema, unix_seconds};
use crate::clock::Clock;
use crate::sealed::{EncodedImage, RecognitionCompletion, SealedBatch};
use crate::wire;

type Result<T> = std::result::Result<T, OutboxError>;

/// 发件箱最多占多少。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Limits {
    /// 记录条数，含缺口声明。
    pub max_records: u64,
    /// 记录与图像文件的总字节数。
    pub max_bytes: u64,
    /// 采集时间早于这么久的放弃上传。`None` 表示不按时间放弃。
    pub max_age: Option<Duration>,
}

impl Default for Limits {
    fn default() -> Self {
        Self { max_records: 50_000, max_bytes: 2 << 30, max_age: Some(Duration::from_secs(30 * 86400)) }
    }
}

/// Hub 对一条记录的结论。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Verdict {
    /// 已经保存，或因为墓碑丢弃了：删掉本地的。
    Concluded,
    /// 永久拒绝：只留元数据与原因，不挡住后面的。
    Rejected(String),
    /// 到这个时刻之后再试。
    Postponed { until: Timestamp, reason: String },
}

pub(super) struct Settlement {
    pub seq: i64,
    pub token: i64,
    pub verdict: Verdict,
}

/// 等着在 Hub 上执行的删除。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct PendingErase {
    pub id: i64,
    pub range: TimeRange,
}

/// 发件箱里还有什么。只有数量、时刻与流的标识。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct OutboxStatus {
    pub stream_id: String,
    /// 用到的最后一个序号。
    pub last_seq: i64,
    pub batches: u64,
    /// 已经识别出来、等着上传的补写。
    pub recognitions: u64,
    /// 还在等事后识别文字的面，包括与别的面画面相同、共用一次识别的。它们所在的批次可能已经上传。
    pub awaiting_recognition: u64,
    /// 还没有告诉 Hub 的缺口声明。
    pub gaps: u64,
    pub images: u64,
    /// 记录与图像文件的字节数。
    pub bytes: u64,
    /// 还没交出的批次与补写里最早、最晚的。
    pub oldest: Option<Timestamp>,
    pub newest: Option<Timestamp>,
    /// Hub 上一次收下记录的时刻。
    pub last_accepted: Option<Timestamp>,
    /// 因为容量或期限而放弃的批次与补写，跨重启累计。
    pub overflowed: u64,
    /// 声明过的缺口，跨重启累计。
    pub gaps_declared: u64,
    /// Hub 永久拒绝的。只留着元数据。
    pub dead_letters: u64,
    /// 等着在 Hub 上执行的删除，做完之前不上传。
    pub pending_erases: u64,
}

impl OutboxStatus {
    /// 还没有交给 Hub 的批次与补写。缺口声明不算：它不是用户的内容。
    pub fn pending(&self) -> u64 {
        self.batches + self.recognitions
    }

    /// 占着容量的全部记录。
    pub fn records(&self) -> u64 {
        self.pending() + self.gaps
    }
}

pub(super) struct Outbox {
    directory: PathBuf,
    platform: &'static str,
    limits: Limits,
    clock: Arc<dyn Clock>,
    /// 数据库与图像文件用同一把锁。"写文件，再插入引用它的记录"与"删除记录，再删没人引用的文件"都不在一个事务里：
    /// 不互斥的话，一条记录的结论刚释放一张图、另一条又引用同一张时，后删的文件正是新记录要用的那份。
    store: Mutex<Store>,
}

pub(super) struct Store {
    pub connection: Connection,
    files: BlobFiles,
    stream_id: String,
    /// 图像文件已经落盘、事务还没有提交时调用。
    #[cfg(test)]
    pub before_commit: Option<Box<dyn Fn() -> Result<()> + Send>>,
}

/// 死信只留最近的这么多条。
const MAX_DEAD_LETTERS: i64 = 1000;

impl Outbox {
    /// 打开 `directory` 里的发件箱，没有时建立。`platform` 是契约里的平台名。
    ///
    /// 内容坏了、读不出来时改名留在旁边，换一个新的发件箱与新的流；暂时用不了（磁盘满、没有权限）时报错。
    pub fn open(directory: &Path, platform: &'static str, limits: Limits, clock: Arc<dyn Clock>) -> Result<Self> {
        let now = clock.now();
        let (connection, stream_id) = match Self::open_stream(directory, platform) {
            Err(error) if schema::is_unreadable(error) => {
                tracing::error!(%error, "the outbox cannot be read; it was moved aside and a new stream starts");
                schema::move_aside(directory, now)?;
                Self::open_stream(directory, platform)?
            }
            opened => opened?,
        };
        if let Some(parent) = directory.parent() {
            schema::remove_unreadable(parent, Some(schema::name(directory)?), Some(schema::UNREADABLE_LIFETIME), now)?;
        }
        let files = BlobFiles::new(directory.join(schema::BLOBS));
        let known = connection
            .prepare("SELECT sha256 FROM blob")?
            .query_map([], |row| row.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        files.sweep(&known)?;
        let store = Store {
            connection,
            files,
            stream_id,
            #[cfg(test)]
            before_commit: None,
        };
        Ok(Self { directory: directory.to_owned(), platform, limits, clock, store: Mutex::new(store) })
    }

    /// 以同样的设置打开另一个发件箱。
    pub fn open_another(&self, directory: &Path) -> Result<Self> {
        Self::open(directory, self.platform, self.limits, self.clock.clone())
    }

    fn open_stream(directory: &Path, platform: &str) -> Result<(Connection, String)> {
        let mut connection = schema::open(directory)?;
        let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let stream_id = match records::meta(&tx, "stream_id")? {
            Some(existing) => existing,
            None => {
                let created = new_stream_id(platform);
                records::set_meta(&tx, "stream_id", &created)?;
                created
            }
        };
        deferred::detach_orphans(&tx)?;
        tx.commit()?;
        Ok((connection, stream_id))
    }

    pub fn directory(&self) -> &Path {
        &self.directory
    }

    pub fn limits(&self) -> &Limits {
        &self.limits
    }

    /// 发件流标识。
    pub fn stream_id(&self) -> String {
        self.lock().stream_id.clone()
    }

    /// 换一个新的流接着发。积压的记录与它们的序号不变，空出来的序号用缺口占住。
    pub fn restart_stream(&self) -> Result<()> {
        let stream_id = new_stream_id(self.platform);
        let mut store = self.lock();
        store.write(|tx, _| {
            records::set_meta(tx, "stream_id", &stream_id)?;
            records::fill_holes(tx)
        })?;
        store.stream_id = stream_id;
        Ok(())
    }

    pub fn now(&self) -> Timestamp {
        self.clock.now()
    }

    pub fn lock(&self) -> MutexGuard<'_, Store> {
        // 持锁时崩溃的操作由事务回滚，数据仍然一致。
        self.store.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn write<T>(&self, work: impl FnOnce(&Transaction<'_>, &mut Released) -> Result<T>) -> Result<T> {
        self.lock().write(work)
    }

    fn enforce_limits(&self, tx: &Transaction<'_>, released: &mut Released) -> Result<()> {
        records::enforce_limits(tx, &self.limits, unix_seconds(self.now()), released)
    }

    // MARK: 写入

    /// 写入一个批次，连同它引用的图像与等着事后识别的面。返回 `false`：落在删除过的时间段里，没有写入。
    pub fn append(&self, batch: &SealedBatch) -> Result<bool> {
        let mut message = wire::encode_batch(batch, self.platform);
        let wall_time = unix_seconds(batch.wall_time);
        let mut store = self.lock();
        let mut images = KeptImages::default();
        // 契约里的面与批次里的一一对应（多出上限的不在其中）。
        let surfaces = &batch.surfaces[..message.surfaces.len()];
        for (surface, sealed) in message.surfaces.iter_mut().zip(surfaces) {
            if !store.keep_image(wire::encoded(sealed.image.as_ref()), &mut images) {
                surface.image = MessageField::none();
            }
        }
        let batch_id = &message.batch_id;
        let record = NewRecord {
            kind: RecordKind::Batch,
            item_id: Some(batch_id),
            wall_time: Some(wall_time),
            body: message.encode_to_vec(),
        };
        store.keeping(&images, |tx, released| {
            if is_erased(tx, wall_time)? {
                return Ok(false);
            }
            record.append(tx, &images.kept)?;
            for surface in surfaces {
                if let Some(deferral) = &surface.local.deferral {
                    deferred::insert(tx, surface, deferral, batch_id, wall_time)?;
                }
            }
            images.declare_lost(tx, wall_time)?;
            self.enforce_limits(tx, released)?;
            Ok(true)
        })
    }

    /// 写入事后识别的补写，返回写进去的那些面。已经不在等待中的（用户删除了、已经补过）不写，不复活。
    pub fn complete(&self, completions: &[RecognitionCompletion]) -> Result<Vec<Uuid>> {
        let mut store = self.lock();
        let mut images = KeptImages::default();
        let mut prepared = Vec::with_capacity(completions.len());
        for completion in completions {
            let mut message = wire::encode_completion(completion);
            let first = images.kept.len();
            let is_kept = store.keep_image(wire::encoded(completion.image.as_ref()), &mut images);
            if !is_kept {
                message.image = MessageField::none();
            }
            prepared.push(Prepared { id: completion.surface_id, message, images: first..images.kept.len(), is_kept });
        }
        store.keeping(&images, |tx, released| {
            let mut waiting = Vec::with_capacity(prepared.len());
            for item in prepared {
                if let Some(wall_time) = deferred::take(tx, &item.message.surface_id)?
                    && !is_erased(tx, wall_time)?
                {
                    waiting.push((wall_time, item));
                }
            }
            // Hub 按序号处理，而且只与更早的面比较：从早到晚，同一个窗口上相同的画面才只存一份。
            waiting.sort_by(|(a, _), (b, _)| a.total_cmp(b));
            let mut written = Vec::with_capacity(waiting.len());
            for (wall_time, item) in waiting {
                let record = NewRecord {
                    kind: RecordKind::Recognition,
                    item_id: Some(&item.message.surface_id),
                    wall_time: Some(wall_time),
                    body: item.message.encode_to_vec(),
                };
                record.append(tx, &images.kept[item.images])?;
                if !item.is_kept {
                    records::declare_lost_images(tx, 1, Some(wall_time))?;
                }
                written.push(item.id);
            }
            self.enforce_limits(tx, released)?;
            Ok(written)
        })
    }

    /// 按上限裁剪一次。写入时会自动做；没有新的写入时也要按期限过期的（没有在用的发件箱）由调用方来调。
    pub fn trim(&self) -> Result<()> {
        self.write(|tx, released| self.enforce_limits(tx, released))
    }

    // MARK: 上传

    /// 现在可以发的记录，按序号。条数与字节（正文加上还没上传的图像）有上限，至少给一条。
    ///
    /// 坏了的、大得发不出去的在这里换成缺口声明：它们不能永远挡在前面，也不能静默消失。
    pub fn due(&self, max_records: usize, max_bytes: u64) -> Result<Vec<Record>> {
        let now = unix_seconds(self.now());
        self.write(|tx, released| {
            // 只读索引：重试时刻在表里排在正文之后，按表扫描要把积压的正文读一遍。
            let sql = "SELECT seq FROM record INDEXED BY record_next_attempt
                       WHERE next_attempt <= ?1 OR next_attempt > ?2 ORDER BY seq LIMIT ?3";
            let latest = now + 2.0 * MAX_POSTPONEMENT.as_secs_f64();
            let seqs: Vec<i64> = tx
                .prepare_cached(sql)?
                .query_map(params![now, latest, max_records], |row| row.get(0))?
                .collect::<rusqlite::Result<_>>()?;
            let mut due: Vec<Record> = Vec::new();
            let mut bytes = 0;
            for seq in seqs {
                let Some(record) = records::read_or_replace(tx, seq, released)? else { continue };
                let waiting: u64 =
                    record.images.iter().filter(|image| !image.is_uploaded).map(|image| image.bytes).sum();
                bytes += record.bytes + waiting;
                if !due.is_empty() && bytes > max_bytes {
                    break;
                }
                due.push(record);
            }
            Ok(due)
        })
    }

    /// 最早的下一次重试时刻；没有记录时为 `None`。
    pub fn next_attempt(&self) -> Result<Option<Timestamp>> {
        let next: Option<f64> =
            self.lock().connection.query_row("SELECT MIN(next_attempt) FROM record", [], |row| row.get(0))?;
        next.map(from_unix_seconds).transpose()
    }

    /// 因为 `reason` 推迟的记录马上可以再发。
    pub fn stop_waiting_for(&self, reason: &'static str) -> Result<()> {
        let now = unix_seconds(self.now());
        self.write(|tx, _| {
            // 只看推迟了的那几条：原因在表里排在正文之后，按表扫描要把积压的正文读一遍。
            let sql = "UPDATE record INDEXED BY record_next_attempt SET next_attempt = 0
                       WHERE next_attempt > ?1 AND last_reason = ?2";
            tx.execute(sql, params![now, reason])?;
            Ok(())
        })
    }

    /// 图像文件的字节。文件不见了，或内容与哈希对不上时为 `None`。
    pub fn image(&self, sha256: &str) -> Option<Bytes> {
        self.lock().files.read(sha256)
    }

    pub fn mark_uploaded(&self, sha256s: &[String], is_uploaded: bool) -> Result<()> {
        self.write(|tx, _| {
            let mut statement = tx.prepare_cached("UPDATE blob SET uploaded = ?1 WHERE sha256 = ?2")?;
            for sha256 in sha256s {
                statement.execute(params![is_uploaded, sha256])?;
            }
            Ok(())
        })
    }

    /// 一次请求的全部结论，在一个事务里处理：中途崩溃时整批重发，Hub 按标识判重。
    pub fn settle(&self, settlements: &[Settlement]) -> Result<()> {
        let now = unix_seconds(self.now());
        self.write(|tx, released| {
            if settlements.iter().any(|settlement| settlement.verdict == Verdict::Concluded) {
                records::set_meta(tx, "last_accepted", &now.to_string())?;
            }
            for Settlement { seq, token, verdict } in settlements {
                if !records::is_current(tx, *seq, *token)? {
                    continue;
                }
                match verdict {
                    Verdict::Concluded => records::delete(tx, *seq, released)?,
                    Verdict::Rejected(reason) => {
                        tx.execute(
                            "INSERT OR REPLACE INTO dead_letter (seq, kind, item_id, wall_time, reason, at)
                             SELECT seq, kind, item_id, wall_time, ?2, ?3 FROM record WHERE seq = ?1",
                            params![seq, reason, now],
                        )?;
                        tx.execute(
                            "DELETE FROM dead_letter WHERE seq NOT IN
                             (SELECT seq FROM dead_letter ORDER BY seq DESC LIMIT ?1)",
                            [MAX_DEAD_LETTERS],
                        )?;
                        records::delete(tx, *seq, released)?;
                    }
                    Verdict::Postponed { until, reason } => {
                        tx.prepare_cached(
                            "UPDATE record SET attempts = attempts + 1, next_attempt = ?2, last_reason = ?3
                             WHERE seq = ?1",
                        )?
                        .execute(params![seq, unix_seconds(*until), reason])?;
                    }
                }
            }
            Ok(())
        })
    }

    /// 一条记录的一张图像发不出去（Hub 不收、本机的文件丢失）：去掉它，另记一条缺口。
    pub fn drop_image(&self, record: &Record, sha256: &str) -> Result<()> {
        self.write(|tx, released| {
            if !records::is_current(tx, record.seq, record.token)? {
                return Ok(());
            }
            let images = records::strip_images(tx, record.seq, Some(sha256), released)?;
            if images > 0 {
                records::declare_lost_images(tx, images, record.wall_time)?;
            }
            Ok(())
        })
    }

    // MARK: 删除与墓碑

    /// 用户删除一个时间段，本机这一侧：这段时间的记录换成缺口、等待中的事后识别去掉、记下这段时间，
    /// 并留下一条等着在 Hub 上执行的删除。返回它的编号；整段都在未来、没有可删的时为 `None`。
    pub fn erase(&self, range: TimeRange) -> Result<Option<i64>> {
        self.erase_until_now(range, false)
    }

    /// 只清本机的一个时间段，不安排在 Hub 上的删除：这个发件箱现在不上传，Hub 上的由正在用的那个执行。
    pub fn erase_locally(&self, range: TimeRange) -> Result<()> {
        self.erase_until_now(range, true).map(drop)
    }

    /// 记下的时间段只到现在为止，与 Hub 一样：用户要删的是已经有的内容。记到未来的话，之后正常采到的会一直被它丢掉，
    /// 欠着的删除在 Hub 恢复之后也会多删这期间的。时钟往回调过时，已经存着的可能晚于现在，那些也要删到。
    fn erase_until_now(&self, range: TimeRange, is_done_on_hub: bool) -> Result<Option<i64>> {
        let (start, end) = (unix_seconds(range.start()), unix_seconds(range.end()));
        let now = unix_seconds(self.now());
        let erased = self.write(|tx, released| {
            let newest: f64 = tx.query_row(
                "SELECT MAX(COALESCE((SELECT MAX(wall_time) FROM record WHERE wall_time <= ?1), ?2),
                            COALESCE((SELECT MAX(wall_time) FROM deferred WHERE wall_time <= ?1), ?2), ?2)",
                [end, now],
                |row| row.get(0),
            )?;
            let end = end.min(newest);
            if start > end {
                return Ok(None);
            }
            tx.execute(
                "INSERT INTO erased_range (start_time, end_time, host_erased, created_at) VALUES (?1, ?2, ?3, ?4)",
                params![start, end, is_done_on_hub, now],
            )?;
            let id = tx.last_insert_rowid();
            remove_between(tx, start, end, released)?;
            Ok(Some(id))
        })?;
        self.forget_removed()?;
        Ok(erased)
    }

    /// Hub 下发的墓碑：清掉命中的记录与等待，记下处理到的编号。可以重复执行。
    pub fn apply_tombstone(&self, seq: i64, range: TimeRange) -> Result<()> {
        let (start, end) = (unix_seconds(range.start()), unix_seconds(range.end()));
        let now = unix_seconds(self.now());
        self.write(|tx, released| {
            tx.execute(
                "INSERT INTO erased_range (start_time, end_time, host_tombstone, host_erased, created_at)
                 SELECT ?1, ?2, ?3, 1, ?4 WHERE NOT EXISTS (SELECT 1 FROM erased_range WHERE host_tombstone = ?3)",
                params![start, end, seq, now],
            )?;
            remove_between(tx, start, end, released)?;
            if seq > records::counter(tx, "tombstone_ack")?.unwrap_or(0) {
                records::set_meta(tx, "tombstone_ack", &seq.to_string())?;
            }
            Ok(())
        })?;
        self.forget_removed()
    }

    /// 用户不要里面还没有上传的内容了。以后还能接着用：不记成删除过的时间段，欠着的删除也留着。
    pub fn clear(&self) -> Result<()> {
        self.write(|tx, released| remove_between(tx, f64::MIN, f64::MAX, released))?;
        self.forget_removed()
    }

    /// 删掉的内容不能还留在预写日志里；读不出来而改名留下的发件箱无法按时间段处理，整个删掉。
    fn forget_removed(&self) -> Result<()> {
        self.lock().connection.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?;
        if let Some(parent) = self.directory.parent() {
            schema::remove_unreadable(parent, Some(schema::name(&self.directory)?), None, self.now())?;
        }
        Ok(())
    }

    /// 这台设备处理到的墓碑编号，随下一次请求告诉 Hub。
    pub fn tombstone_ack(&self) -> Result<i64> {
        Ok(records::counter(&self.lock().connection, "tombstone_ack")?.unwrap_or(0))
    }

    pub fn pending_hub_erases(&self) -> Result<Vec<PendingErase>> {
        let store = self.lock();
        let mut statement = store
            .connection
            .prepare_cached("SELECT id, start_time, end_time FROM erased_range WHERE host_erased = 0 ORDER BY id")?;
        let rows = statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?;
        rows.map(|row| {
            let (id, start, end) = row?;
            Ok(PendingErase { id, range: TimeRange::new(from_unix_seconds(start)?, from_unix_seconds(end)?) })
        })
        .collect()
    }

    pub fn mark_hub_erased(&self, id: i64) -> Result<()> {
        self.write(|tx, _| {
            tx.execute("UPDATE erased_range SET host_erased = 1 WHERE id = ?1", [id])?;
            Ok(())
        })
    }

    // MARK: 并入没有在用的发件箱（见 `set_aside`）

    /// 下一条要并走的记录，不看重试时刻。缺口声明不并：它说的是原来那个流。
    pub fn next_to_move(&self) -> Result<Option<Record>> {
        self.write(|tx, released| {
            loop {
                let sql = "SELECT MIN(seq) FROM record WHERE kind != 'gap'";
                let seq: Option<i64> = tx.prepare_cached(sql)?.query_row([], |row| row.get(0))?;
                let Some(seq) = seq else { return Ok(None) };
                if let Some(record) = records::read_or_replace(tx, seq, released)? {
                    return Ok(Some(record));
                }
            }
        })
    }

    /// 把 `source` 的一条记录并进来：换成这个流的新序号，图像与还在等的事后识别一起带过来。重复调用不重复写入。
    /// 返回 `false`：落在这里删除过的时间段里，没有写。之后由调用方在 `source` 里交代它（[`Self::hand_over`]）。
    pub fn adopt(&self, record: &Record, images: &[Bytes], source: &Outbox) -> Result<bool> {
        let (stream_id, waiting) = {
            let source = source.lock();
            let waiting = match (record.kind, &record.item_id) {
                (RecordKind::Batch, Some(batch_id)) => deferred::of_batch(&source.connection, batch_id)?,
                _ => Vec::new(),
            };
            (source.stream_id.clone(), waiting)
        };
        let mut store = self.lock();
        let kept = record.images.iter().map(|image| ImageInfo { is_uploaded: false, ..image.clone() }).collect();
        let kept = KeptImages { kept, lost: 0 };
        let files = &store.files;
        let copied = record.images.iter().zip(images).try_for_each(|(image, data)| files.write(&image.sha256, data));
        let new = NewRecord {
            kind: record.kind,
            item_id: record.item_id.as_deref(),
            wall_time: record.wall_time,
            body: records::encode(&record.body),
        };
        store.keeping(&kept, |tx, released| {
            copied?;
            let origin = params![stream_id, record.seq];
            let is_known: bool = tx
                .prepare_cached("SELECT EXISTS(SELECT 1 FROM adopted WHERE stream_id = ?1 AND seq = ?2)")?
                .query_row(origin, |row| row.get(0))?;
            let is_erased = match record.wall_time {
                Some(wall_time) => is_erased(tx, wall_time)?,
                None => false,
            };
            if is_known || is_erased {
                return Ok(is_known);
            }
            new.append(tx, &kept.kept)?;
            deferred::restore(tx, &waiting)?;
            tx.prepare_cached("INSERT INTO adopted (stream_id, seq) VALUES (?1, ?2)")?.execute(origin)?;
            self.enforce_limits(tx, released)?;
            Ok(true)
        })
    }

    /// 一条记录已经并进别的发件箱。序号用缺口占住：这个流以后接着用时，有空洞的话 Hub 的水位会一直停在那里。
    pub fn hand_over(&self, record: &Record) -> Result<()> {
        self.write(|tx, released| {
            if records::is_current(tx, record.seq, record.token)? {
                records::discard(tx, "r.seq = ?1", [record.seq], Reason::Moved, released)?;
            }
            Ok(())
        })
    }

    /// `stream_id` 已经并完、不会再来：不必再记它的序号。
    pub fn forget_adopted(&self, stream_id: &str) -> Result<()> {
        self.write(|tx, _| {
            tx.execute("DELETE FROM adopted WHERE stream_id = ?1", [stream_id])?;
            Ok(())
        })
    }

    // MARK: 状态

    pub fn status(&self) -> Result<OutboxStatus> {
        let store = self.lock();
        let connection = &store.connection;
        let mut status = OutboxStatus { stream_id: store.stream_id.clone(), ..Default::default() };
        let mut statement = connection.prepare_cached("SELECT kind, items, bytes FROM temp.usage")?;
        let mut rows = statement.query([])?;
        while let Some(row) = rows.next()? {
            let items = row.get(1)?;
            status.bytes += row.get::<_, u64>(2)?;
            match row.get_ref(0)?.as_str()? {
                "batch" => status.batches = items,
                "recognition" => status.recognitions = items,
                "gap" => status.gaps = items,
                _ => status.images = items,
            }
        }
        let count = |sql: &str| -> Result<u64> { Ok(connection.prepare_cached(sql)?.query_row([], |row| row.get(0))?) };
        status.awaiting_recognition = count("SELECT COUNT(*) FROM deferred")?;
        status.dead_letters = count("SELECT COUNT(*) FROM dead_letter")?;
        status.pending_erases = count("SELECT COUNT(*) FROM erased_range WHERE host_erased = 0")?;
        let total =
            |key| -> Result<u64> { Ok(records::counter(connection, key)?.map_or(0, |n| n.try_into().unwrap_or(0))) };
        status.overflowed = total("overflowed_records")?;
        status.gaps_declared = total("gaps_declared")?;
        status.last_seq = records::counter(connection, "next_seq")?.map_or(0, |next| next - 1);
        let time = |sql: &str| -> Result<Option<Timestamp>> {
            let seconds: Option<f64> = connection.prepare_cached(sql)?.query_row([], |row| row.get(0))?;
            seconds.map(from_unix_seconds).transpose()
        };
        // 分开查，各用一次索引。
        status.oldest = time("SELECT MIN(wall_time) FROM record WHERE wall_time IS NOT NULL")?;
        status.newest = time("SELECT MAX(wall_time) FROM record WHERE wall_time IS NOT NULL")?;
        let accepted = records::meta(connection, "last_accepted")?.and_then(|text| text.parse().ok());
        status.last_accepted = accepted.map(from_unix_seconds).transpose()?;
        Ok(status)
    }
}

impl Store {
    fn write<T>(&mut self, work: impl FnOnce(&Transaction<'_>, &mut Released) -> Result<T>) -> Result<T> {
        let mut released = Vec::new();
        let tx = self.connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let value = work(&tx, &mut released)?;
        #[cfg(test)]
        if let Some(hook) = &self.before_commit {
            hook()?;
        }
        tx.commit()?;
        self.files.remove(&released);
        Ok(value)
    }

    /// 图像先落盘，之后才写引用它的记录。返回 `false`：有图像但留不下来，它的引用要去掉，文字照常。
    fn keep_image(&self, image: Option<&EncodedImage>, images: &mut KeptImages) -> bool {
        let Some(image) = image else { return true };
        let written = if hash_text(image.data()) == image.sha256() {
            self.files.write(image.sha256(), image.data())
        } else {
            Err(std::io::ErrorKind::InvalidData.into())
        };
        match written {
            Ok(()) => {
                images.kept.push(ImageInfo {
                    sha256: image.sha256().to_owned(),
                    content_type: image.format().content_type().to_owned(),
                    bytes: image.data().len() as u64,
                    is_uploaded: false,
                });
                true
            }
            Err(error) => {
                tracing::error!(kind = %error.kind(), "a sealed image could not be kept in the outbox");
                images.lost += 1;
                false
            }
        }
    }

    /// 执行一个引用 `images` 的写入。没有写成时，刚落盘的图像可能没有人引用，删掉。
    fn keeping<T>(
        &mut self,
        images: &KeptImages,
        work: impl FnOnce(&Transaction<'_>, &mut Released) -> Result<T>,
    ) -> Result<T> {
        let written = self.write(work);
        let mut unused = Vec::new();
        for image in &images.kept {
            let mut statement =
                self.connection.prepare_cached("SELECT EXISTS(SELECT 1 FROM blob WHERE sha256 = ?1)")?;
            if !statement.query_row([&image.sha256], |row| row.get::<_, bool>(0))? {
                unused.push(image.sha256.clone());
            }
        }
        self.files.remove(&unused);
        written
    }
}

/// 准备好写入的一条补写。
struct Prepared {
    id: Uuid,
    message: hub::RecognitionCompletion,
    /// 它的图像在 [`KeptImages::kept`] 里的位置。
    images: Range<usize>,
    /// 没有图像，或图像留下来了。
    is_kept: bool,
}

/// 一次写入带来的图像。
#[derive(Default)]
struct KeptImages {
    kept: Vec<ImageInfo>,
    /// 没能留下来的张数。
    lost: i64,
}

impl KeptImages {
    fn declare_lost(&self, tx: &Transaction<'_>, wall_time: f64) -> Result<()> {
        if self.lost == 0 { Ok(()) } else { records::declare_lost_images(tx, self.lost, Some(wall_time)) }
    }
}

/// Hub 只收 `[A-Za-z0-9._:-]`。
fn new_stream_id(platform: &str) -> String {
    format!("{platform}-{}", Uuid::new_v4())
}

/// 去掉一个时间段的记录、死信与等着的事后识别。
fn remove_between(tx: &Transaction<'_>, start: f64, end: f64, released: &mut Released) -> Result<()> {
    deferred::remove_between(tx, start, end)?;
    tx.execute("DELETE FROM dead_letter WHERE wall_time >= ?1 AND wall_time <= ?2", [start, end])?;
    records::discard(tx, "r.wall_time >= ?1 AND r.wall_time <= ?2", [start, end], Reason::Erased, released)
}

fn is_erased(tx: &Transaction<'_>, wall_time: f64) -> Result<bool> {
    let mut statement =
        tx.prepare_cached("SELECT EXISTS(SELECT 1 FROM erased_range WHERE start_time <= ?1 AND end_time >= ?1)")?;
    Ok(statement.query_row([wall_time], |row| row.get(0))?)
}
