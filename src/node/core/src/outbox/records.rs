//! 发件箱里的记录、图像清单与缺口声明。这里的函数都在调用方的事务里执行。

use std::time::Duration;

use amai_contract::hub::{self, stream_record::Body};
use buffa::Message;
use rusqlite::types::{FromSql, FromSqlError, FromSqlResult, ToSql, ToSqlOutput, ValueRef};
use rusqlite::{Connection, OptionalExtension, Params, Row, Transaction, params};
use sha2::{Digest, Sha256};

use super::store::Limits;
use super::{OutboxError, deferred, from_unix_seconds, unix_seconds};
use crate::wire;

type Result<T> = std::result::Result<T, OutboxError>;

/// 不再有记录引用的图像。提交之后才删文件：先删的话，事务没有提交成功时记录会指向已经不在的文件。
pub(super) type Released = Vec<String>;

/// 推迟最多这么久。比它更远的重试时刻只能是系统时间被往回调过，当作已经到了。
pub(super) const MAX_POSTPONEMENT: Duration = Duration::from_secs(3600);

/// 一条记录最大多少。Hub 的一次请求最多 8 MiB，更大的永远发不出去。
const MAX_RECORD_BYTES: usize = 7 << 20;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum RecordKind {
    Batch,
    Recognition,
    Gap,
}

impl RecordKind {
    const ALL: [Self; 3] = [Self::Batch, Self::Recognition, Self::Gap];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Batch => "batch",
            Self::Recognition => "recognition",
            Self::Gap => "gap",
        }
    }
}

impl FromSql for RecordKind {
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        let text = value.as_str()?;
        Self::ALL.into_iter().find(|kind| kind.as_str() == text).ok_or(FromSqlError::InvalidType)
    }
}

impl ToSql for RecordKind {
    fn to_sql(&self) -> rusqlite::Result<ToSqlOutput<'_>> {
        Ok(self.as_str().into())
    }
}

/// 一条待上传的记录。
pub(super) struct Record {
    pub seq: i64,
    /// 这条记录在本机的版本。同一个序号的记录换成缺口、去掉图像之后会变，旧的结论因此不会作用在新的记录上。
    pub token: i64,
    pub kind: RecordKind,
    /// 批次的标识，或补写的那个面的标识。
    pub item_id: Option<String>,
    pub wall_time: Option<f64>,
    pub attempts: u32,
    /// 编码后的字节数。
    pub bytes: u64,
    pub body: Body,
    pub images: Vec<ImageInfo>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct ImageInfo {
    pub sha256: String,
    pub content_type: String,
    pub bytes: u64,
    /// Hub 说过它有这张图。
    pub is_uploaded: bool,
}

impl Record {
    /// 内容与写进去时不同（磁盘损坏），或大得一次请求放不下时为 `None`。
    pub fn read(connection: &Connection, seq: i64) -> Result<Option<Self>> {
        let mut statement = connection.prepare_cached(
            "SELECT token, kind, item_id, wall_time, body, digest, attempts FROM record WHERE seq = ?1",
        )?;
        let mut rows = statement.query([seq])?;
        let Some(row) = rows.next()? else { return Ok(None) };
        let (body, digest) = (row.get_ref(4)?.as_blob()?, row.get_ref(5)?.as_blob()?);
        if body.len() > MAX_RECORD_BYTES || Sha256::digest(body)[..] != *digest {
            return Ok(None);
        }
        let kind = row.get(1)?;
        let bytes = body.len() as u64;
        let body = match kind {
            RecordKind::Batch => hub::SealedBatch::decode_from_slice(body).map(Body::from),
            RecordKind::Recognition => hub::RecognitionCompletion::decode_from_slice(body).map(Body::from),
            RecordKind::Gap => hub::GapNotice::decode_from_slice(body).map(Body::from),
        };
        let Ok(body) = body else { return Ok(None) };
        Ok(Some(Self {
            seq,
            token: row.get(0)?,
            kind,
            item_id: row.get(2)?,
            wall_time: row.get(3)?,
            attempts: row.get(6)?,
            bytes,
            body,
            images: images_of(connection, seq)?,
        }))
    }
}

/// 读一条在表里的记录。读不出来的换成缺口声明，返回 `None`：它不能永远挡在前面，也不能静默消失。
pub(super) fn read_or_replace(tx: &Transaction<'_>, seq: i64, released: &mut Released) -> Result<Option<Record>> {
    let record = Record::read(tx, seq)?;
    if record.is_none() {
        tracing::error!("an outbox record is damaged; a gap takes its place");
        // 缺口声明自己坏了：它不算被放弃的记录，按它占住的序号重写一条。
        let mut statement =
            tx.prepare_cached("DELETE FROM record WHERE seq = ?1 AND kind = 'gap' RETURNING last_seq")?;
        match statement.query_row([seq], |row| row.get(0)).optional()? {
            Some(last_seq) => Loss::default().declare(tx, Reason::Failure, Some((seq, last_seq)))?,
            None => discard(tx, "r.seq = ?1", [seq], Reason::Failure, released)?,
        }
    }
    Ok(record)
}

/// 去掉消息里对图像的引用（`only` 时只去掉那一张的），返回去掉了几处。没有保存图像的原因（withheld）留着。
fn remove_images(body: &mut Body, only: Option<&str>) -> i64 {
    let mut removed = 0;
    let mut remove = |image: &mut buffa::MessageField<hub::ImageRef, buffa::Inline<hub::ImageRef>>| {
        let sha256 = image.as_option().map(|image| image.sha256.as_str()).filter(|sha256| !sha256.is_empty());
        if sha256.is_some_and(|sha256| only.is_none_or(|only| sha256 == only)) {
            image.take();
            removed += 1;
        }
    };
    match body {
        Body::Batch(batch) => batch.surfaces.iter_mut().for_each(|surface| remove(&mut surface.image)),
        Body::Recognition(completion) => remove(&mut completion.image),
        Body::Gap(_) => {}
    }
    removed
}

pub(super) fn encode(body: &Body) -> Vec<u8> {
    match body {
        Body::Batch(batch) => batch.encode_to_vec(),
        Body::Recognition(completion) => completion.encode_to_vec(),
        Body::Gap(gap) => gap.encode_to_vec(),
    }
}

// MARK: 写入与删除

pub(super) struct NewRecord<'a> {
    pub kind: RecordKind,
    pub item_id: Option<&'a str>,
    pub wall_time: Option<f64>,
    pub body: Vec<u8>,
}

impl NewRecord<'_> {
    /// 追加到流的末尾，占用下一个序号。
    pub fn append(&self, tx: &Transaction<'_>, images: &[ImageInfo]) -> Result<()> {
        let seq = next_value(tx, "next_seq")?;
        self.insert(tx, seq, seq)?;
        for image in images {
            tx.prepare_cached(
                "INSERT INTO blob (sha256, content_type, bytes) VALUES (?1, ?2, ?3) ON CONFLICT(sha256) DO NOTHING",
            )?
            .execute(params![image.sha256, image.content_type, image.bytes])?;
            tx.prepare_cached("INSERT OR IGNORE INTO record_blob (seq, sha256) VALUES (?1, ?2)")?
                .execute(params![seq, image.sha256])?;
        }
        Ok(())
    }

    fn insert(&self, tx: &Transaction<'_>, seq: i64, last_seq: i64) -> Result<()> {
        let token = next_value(tx, "next_token")?;
        tx.prepare_cached(
            "INSERT INTO record (seq, last_seq, token, kind, item_id, wall_time, body, digest, bytes)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        )?
        .execute(params![
            seq,
            last_seq,
            token,
            self.kind,
            self.item_id,
            self.wall_time,
            self.body,
            &Sha256::digest(&self.body)[..],
            self.body.len()
        ])?;
        Ok(())
    }
}

/// 这条记录还是取出来时的那个版本。
pub(super) fn is_current(tx: &Transaction<'_>, seq: i64, token: i64) -> Result<bool> {
    let mut statement = tx.prepare_cached("SELECT EXISTS(SELECT 1 FROM record WHERE seq = ?1 AND token = ?2)")?;
    Ok(statement.query_row([seq, token], |row| row.get(0))?)
}

pub(super) fn delete(tx: &Transaction<'_>, seq: i64, released: &mut Released) -> Result<()> {
    let images = images_of(tx, seq)?;
    // `record_blob` 随外键级联删除。
    tx.prepare_cached("DELETE FROM record WHERE seq = ?1")?.execute([seq])?;
    release_images(tx, images, released)
}

fn images_of(connection: &Connection, seq: i64) -> Result<Vec<ImageInfo>> {
    let mut statement = connection.prepare_cached(
        "SELECT b.sha256, b.content_type, b.bytes, b.uploaded FROM record_blob rb JOIN blob b ON b.sha256 = rb.sha256
         WHERE rb.seq = ?1 ORDER BY b.sha256",
    )?;
    let images = statement.query_map([seq], |row| {
        Ok(ImageInfo { sha256: row.get(0)?, content_type: row.get(1)?, bytes: row.get(2)?, is_uploaded: row.get(3)? })
    })?;
    Ok(images.collect::<rusqlite::Result<_>>()?)
}

/// 从清单里去掉没有别的记录引用的图像。
fn release_images(tx: &Transaction<'_>, images: Vec<ImageInfo>, released: &mut Released) -> Result<()> {
    let mut statement = tx.prepare_cached(
        "DELETE FROM blob WHERE sha256 = ?1 AND NOT EXISTS (SELECT 1 FROM record_blob WHERE sha256 = ?1)",
    )?;
    for image in images {
        if statement.execute([&image.sha256])? > 0 {
            released.push(image.sha256);
        }
    }
    Ok(())
}

// MARK: 放弃与缺口声明

/// 缺口声明的原因（契约 `GapNotice.reason`）。
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Reason {
    Capacity,
    Retention,
    /// 发不出去：图像丢失或被拒收、记录损坏。
    Failure,
    /// 用户删除了这段时间。
    Erased,
    /// 没有丢东西：换新的流之前已经送到的，或并进了另一个发件箱的。
    Moved,
}

impl Reason {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Capacity => "capacity",
            Self::Retention => "retention",
            Self::Failure => "failure",
            Self::Erased => "erased",
            Self::Moved => "reinstall",
        }
    }
}

/// 放弃了多少、是哪段时间的。
#[derive(Default)]
struct Loss {
    batches: i64,
    images: i64,
    times: Option<(f64, f64)>,
}

impl Loss {
    fn cover(&mut self, time: Option<f64>) {
        if let Some(time) = time {
            let (start, end) = self.times.unwrap_or((time, time));
            self.times = Some((start.min(time), end.max(time)));
        }
    }

    /// 写一条缺口声明。`range` 是它占住的序号；`None` 时占用下一个新的序号。
    fn declare(&self, tx: &Transaction<'_>, reason: Reason, range: Option<(i64, i64)>) -> Result<()> {
        let (first, last) = match range {
            Some(range) => range,
            None => {
                let seq = next_value(tx, "next_seq")?;
                (seq, seq)
            }
        };
        let time = |seconds: f64| Ok::<_, OutboxError>(Some(wire::timestamp(from_unix_seconds(seconds)?)).into());
        let notice = hub::GapNotice {
            seq_from: first,
            seq_to: last,
            start_time: self.times.map(|(start, _)| time(start)).transpose()?.unwrap_or_default(),
            end_time: self.times.map(|(_, end)| time(end)).transpose()?.unwrap_or_default(),
            reason: reason.as_str().to_owned(),
            dropped_batches: i32::try_from(self.batches).unwrap_or(i32::MAX),
            dropped_images: i32::try_from(self.images).unwrap_or(i32::MAX),
            ..Default::default()
        };
        let gap = NewRecord { kind: RecordKind::Gap, item_id: None, wall_time: None, body: notice.encode_to_vec() };
        gap.insert(tx, first, last)?;
        self.count(tx, 1)?;
        tracing::info!(reason = reason.as_str(), batches = self.batches, images = self.images, "declared a gap");
        Ok(())
    }

    /// 累计的统计。`sign` 为 -1 时撤回。
    fn count(&self, tx: &Transaction<'_>, sign: i64) -> Result<()> {
        add_counter(tx, "gaps_declared", sign)?;
        add_counter(tx, "dropped_batches", sign * self.batches)?;
        add_counter(tx, "dropped_images", sign * self.images)
    }
}

/// 声明有几张图像发不出去。它们所在的记录还在，文字照常交出。
pub(super) fn declare_lost_images(tx: &Transaction<'_>, images: i64, wall_time: Option<f64>) -> Result<()> {
    let mut loss = Loss { images, ..Default::default() };
    loss.cover(wall_time);
    loss.declare(tx, Reason::Failure, None)
}

/// 用过、但没有记录占住的序号都用缺口占住：换了新的流之后，Hub 从 1 开始数，有空洞时它的水位永远停在那里。
pub(super) fn fill_holes(tx: &Transaction<'_>) -> Result<()> {
    let mut holes = Vec::new();
    let mut next = 1;
    let mut statement = tx.prepare("SELECT seq, last_seq FROM record ORDER BY seq")?;
    let used = statement.query_map([], |row| Ok((row.get(0)?, row.get::<_, i64>(1)?)))?;
    let end = counter(tx, "next_seq")?.unwrap_or(1);
    for range in used.chain([Ok((end, end))]) {
        let (first, last) = range?;
        if first > next {
            holes.push((next, first - 1));
        }
        next = last + 1;
    }
    holes.into_iter().try_for_each(|hole| Loss::default().declare(tx, Reason::Moved, Some(hole)))
}

/// 要放弃的一条记录。
struct Victim {
    seq: i64,
    last_seq: i64,
    kind: RecordKind,
    item_id: Option<String>,
    wall_time: Option<f64>,
    /// 正文与它引用的图像。
    bytes: u64,
    images: i64,
}

/// 不读正文：积压可以有几百 MB。缺口声明从不放弃，它们说明的正是已经放弃的东西。
const VICTIMS: &str = "
    SELECT r.seq, r.last_seq, r.kind, r.item_id, r.wall_time,
           length(r.body) + (SELECT COALESCE(SUM(b.bytes), 0) FROM record_blob rb JOIN blob b ON b.sha256 = rb.sha256
                             WHERE rb.seq = r.seq),
           (SELECT COUNT(*) FROM record_blob rb WHERE rb.seq = r.seq)
    FROM record r WHERE r.kind != 'gap'";

impl Victim {
    fn read(row: &Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            seq: row.get(0)?,
            last_seq: row.get(1)?,
            kind: row.get(2)?,
            item_id: row.get(3)?,
            wall_time: row.get(4)?,
            bytes: row.get(5)?,
            images: row.get(6)?,
        })
    }
}

/// 放弃符合条件的记录（表名是 `r`），以缺口声明占住它们的序号。
pub(super) fn discard(
    tx: &Transaction<'_>,
    condition: &str,
    params: impl Params,
    reason: Reason,
    released: &mut Released,
) -> Result<()> {
    let mut statement = tx.prepare_cached(&format!("{VICTIMS} AND {condition} ORDER BY r.seq"))?;
    let victims = statement.query_map(params, Victim::read)?.collect::<rusqlite::Result<Vec<_>>>()?;
    replace_with_gaps(tx, &victims, reason, released)
}

/// `victims` 按序号排列。每段连续的序号换成一条缺口；它们等着的事后识别一并去掉。
fn replace_with_gaps(tx: &Transaction<'_>, victims: &[Victim], reason: Reason, released: &mut Released) -> Result<()> {
    if victims.is_empty() {
        return Ok(());
    }
    for run in victims.chunk_by(|previous, next| next.seq == previous.last_seq + 1) {
        let [first, ..] = run else { continue };
        let mut from = first.seq;
        let to = run.last().map_or(first.last_seq, |victim| victim.last_seq);
        let mut loss = Loss::default();
        for victim in run {
            if reason != Reason::Moved {
                loss.batches += i64::from(victim.kind == RecordKind::Batch);
                loss.images += victim.images;
                loss.cover(victim.wall_time);
            }
            delete(tx, victim.seq, released)?;
            if let (RecordKind::Batch, Some(batch_id)) = (victim.kind, &victim.item_id) {
                // 批次不会到 Hub 了，它的面不再等事后识别。
                deferred::remove_batch(tx, batch_id)?;
            }
        }
        // 紧接在一条同样原因的缺口之后：并进那一条，不让反复裁剪攒出一串缺口。
        if let Some((seq, notice)) = gap_ending_at(tx, from - 1)?
            && notice.reason == reason.as_str()
        {
            let earlier =
                Loss { batches: notice.dropped_batches.into(), images: notice.dropped_images.into(), times: None };
            delete(tx, seq, released)?;
            // 累计里已经算过那一条，合并之后不重复算。
            earlier.count(tx, -1)?;
            loss.batches += earlier.batches;
            loss.images += earlier.images;
            for time in [&notice.start_time, &notice.end_time] {
                loss.cover(time.as_option().and_then(wire::from_timestamp).map(unix_seconds));
            }
            from = seq;
        }
        loss.declare(tx, reason, Some((from, to)))?;
    }
    if matches!(reason, Reason::Capacity | Reason::Retention) {
        add_counter(tx, "overflowed_records", i64::try_from(victims.len()).unwrap_or(i64::MAX))?;
    }
    // 并走的除外：跟着它等同一次识别的面随后也会并走，那时还要知道跟着谁。停在半路的，下次打开时再分开。
    if reason == Reason::Moved { Ok(()) } else { deferred::detach_orphans(tx) }
}

/// 占住的最后一个序号是 `last_seq` 的缺口声明。读不出来的当作没有：只是少合并一次。
fn gap_ending_at(tx: &Transaction<'_>, last_seq: i64) -> Result<Option<(i64, hub::GapNotice)>> {
    // 各条占住的序号不重叠，只可能是最靠近的那一条。`last_seq` 没有索引，直接找要扫描整张表，而一次删除可以找几千次。
    let mut statement = tx.prepare_cached(
        "SELECT seq, body FROM record
         WHERE seq = (SELECT MAX(seq) FROM record WHERE seq <= ?1) AND kind = 'gap' AND last_seq = ?1",
    )?;
    let found: Option<(i64, Vec<u8>)> =
        statement.query_row([last_seq], |row| Ok((row.get(0)?, row.get(1)?))).optional()?;
    Ok(found.and_then(|(seq, body)| Some((seq, hub::GapNotice::decode_from_slice(&body).ok()?))))
}

/// 去掉一条记录的图像（`only` 时只去掉那一张）、留下文字，返回去掉了几处。记录换一个本地版本。
pub(super) fn strip_images(tx: &Transaction<'_>, seq: i64, only: Option<&str>, released: &mut Released) -> Result<i64> {
    let Some(mut record) = Record::read(tx, seq)? else {
        // 读不出来的记录也发不出去。
        discard(tx, "r.seq = ?1", [seq], Reason::Failure, released)?;
        return Ok(0);
    };
    let removed = remove_images(&mut record.body, only);
    let body = encode(&record.body);
    let token = next_value(tx, "next_token")?;
    tx.prepare_cached("UPDATE record SET body = ?2, digest = ?3, bytes = ?4, token = ?5 WHERE seq = ?1")?
        .execute(params![seq, body, &Sha256::digest(&body)[..], body.len(), token])?;
    tx.prepare_cached("DELETE FROM record_blob WHERE seq = ?1 AND (?2 IS NULL OR sha256 = ?2)")?
        .execute(params![seq, only])?;
    release_images(tx, record.images, released)?;
    Ok(removed)
}

// MARK: 上限

/// 依次放弃：过了期限的，最旧记录的图像（文字更重要，也小得多），最旧的整条。
pub(super) fn enforce_limits(tx: &Transaction<'_>, limits: &Limits, now: f64, released: &mut Released) -> Result<()> {
    if let Some(max_age) = limits.max_age {
        discard(tx, "r.wall_time < ?1", [now - max_age.as_secs_f64()], Reason::Retention, released)?;
    }
    let is_over = |used: Usage| used.records > limits.max_records || used.bytes > limits.max_bytes;
    let mut used = usage(tx)?;
    if !is_over(used) {
        return Ok(());
    }
    // 裁到上限的九成：不在之后每次写入时都再产生一条缺口。
    let trimmed = |limit: u64| limit - limit.div_ceil(10);
    let target = Usage { records: trimmed(limits.max_records), bytes: trimmed(limits.max_bytes) };
    if used.bytes > limits.max_bytes {
        strip_oldest_images(tx, target.bytes, released)?;
        used = usage(tx)?;
    }
    if !is_over(used) {
        return Ok(());
    }
    let mut victims = Vec::new();
    let mut statement = tx.prepare_cached(&format!("{VICTIMS} ORDER BY r.seq"))?;
    for victim in statement.query_map([], Victim::read)? {
        if used.records <= target.records && used.bytes <= target.bytes {
            break;
        }
        let victim = victim?;
        used.records = used.records.saturating_sub(1);
        used.bytes = used.bytes.saturating_sub(victim.bytes);
        victims.push(victim);
    }
    replace_with_gaps(tx, &victims, Reason::Capacity, released)
}

fn strip_oldest_images(tx: &Transaction<'_>, target_bytes: u64, released: &mut Released) -> Result<()> {
    let mut statement = tx.prepare_cached(
        "SELECT rb.seq, r.wall_time FROM record_blob rb JOIN record r ON r.seq = rb.seq ORDER BY rb.seq LIMIT 1",
    )?;
    let mut loss = Loss::default();
    while usage(tx)?.bytes > target_bytes {
        let oldest: Option<(i64, Option<f64>)> =
            statement.query_row([], |row| Ok((row.get(0)?, row.get(1)?))).optional()?;
        let Some((seq, wall_time)) = oldest else { break };
        loss.images += strip_images(tx, seq, None, released)?;
        loss.cover(wall_time);
    }
    if loss.images > 0 {
        loss.declare(tx, Reason::Capacity, None)?;
    }
    Ok(())
}

#[derive(Clone, Copy)]
struct Usage {
    records: u64,
    /// 记录与图像文件。
    bytes: u64,
}

fn usage(tx: &Transaction<'_>) -> Result<Usage> {
    let mut statement =
        tx.prepare_cached("SELECT SUM(items) FILTER (WHERE kind != 'image'), SUM(bytes) FROM temp.usage")?;
    Ok(statement.query_row([], |row| Ok(Usage { records: row.get(0)?, bytes: row.get(1)? }))?)
}

// MARK: 计数器

pub(super) fn meta(connection: &Connection, key: &str) -> Result<Option<String>> {
    let mut statement = connection.prepare_cached("SELECT value FROM meta WHERE key = ?1")?;
    Ok(statement.query_row([key], |row| row.get(0)).optional()?)
}

pub(super) fn set_meta(tx: &Transaction<'_>, key: &str, value: &str) -> Result<()> {
    tx.prepare_cached("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)")?.execute([key, value])?;
    Ok(())
}

/// 没有记过时为 `None`；不是数时算损坏：当作从头计数会复用已经用过的序号。
pub(super) fn counter(connection: &Connection, key: &str) -> Result<Option<i64>> {
    meta(connection, key)?.map(|text| text.parse().map_err(|_| OutboxError::Damaged)).transpose()
}

fn add_counter(tx: &Transaction<'_>, key: &str, amount: i64) -> Result<()> {
    if amount == 0 {
        return Ok(());
    }
    let total = counter(tx, key)?.unwrap_or(0).saturating_add(amount);
    set_meta(tx, key, &total.to_string())
}

/// 从 1 开始、不复用的编号。与使用它的那一行在同一个事务里。
fn next_value(tx: &Transaction<'_>, key: &str) -> Result<i64> {
    let value = counter(tx, key)?.unwrap_or(1);
    set_meta(tx, key, &(value + 1).to_string())?;
    Ok(value)
}
