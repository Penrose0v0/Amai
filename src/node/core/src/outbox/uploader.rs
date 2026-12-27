//! 上传器：把发件箱里的记录送到 Hub。
//!
//! 一轮：先做完等着在 Hub 上执行的删除 → 取出现在可以发的记录 → 图像先问再传 → `Submit` → 按每条的结论处理 → 墓碑。
//!
//! | Hub 对一条记录的结论 | 处理 |
//! |---|---|
//! | 已保存、重复、因墓碑丢弃 | 删除本地的 |
//! | 永久拒绝 | 只留元数据，不挡住后面的 |
//! | 稍后重试 | 留着。缺图像时马上重传重发，其余按 Hub 建议的等待与退避 |
//! | 没有给出 | 留着，按退避重发 |
//!
//! 整个请求失败时退避重试，不因为重试了多久而放弃；放弃只有容量与期限两种原因，由发件箱换成缺口声明。
//! 连续确认的水位（`contiguous_ack`）不用来删除：发件箱从备份恢复之后，新的记录可能用着水位之下的序号，按水位删就丢了。
//!
//! 删除与每一轮互斥：正在发的那一轮先结束，之后发件箱里那段时间的记录换成缺口，再在 Hub 上删除。没能在 Hub 上删成时，
//! 每一轮都先补做它，做完之前不发任何记录。所以删除之后不会再有那段时间的内容送出去。

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use amai_contract::hub::record_result::Disposition;
use amai_contract::hub::{RecordResult, StreamRecord, SubmitRequest, Tombstone};
use connectrpc::ErrorCode;
use tokio::sync::Notify;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::records::{MAX_POSTPONEMENT, Record, RecordKind};
use super::store::{Outbox, Settlement, Verdict};
use super::transport::{ImageUpload, IngestTransport, TransportError};
use super::{EraseError, OutboxError, PurgeDevice, TimeRange, run_blocking};
use crate::wire;

/// 上传的节奏。缺省值是正式使用的取值。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UploadOptions {
    /// 一次请求里的记录与字节（含随它上传的图像）。
    pub max_records: usize,
    pub max_bytes: u64,
    /// 失败之后的等待从这里开始翻倍，到上限为止。
    pub min_backoff: Duration,
    pub max_backoff: Duration,
    /// 没有记录要发时，隔这么久发一次空的请求：取 Hub 下发的墓碑、告诉它处理到了哪里。
    pub idle_poll: Duration,
    /// Hub 不让这台设备上报时的等待。重试多半也一样，所以不频繁；记录都留着。
    pub denied_backoff: Duration,
}

impl Default for UploadOptions {
    fn default() -> Self {
        Self {
            max_records: 100,
            max_bytes: 4 << 20,
            min_backoff: Duration::from_secs(1),
            max_backoff: Duration::from_secs(300),
            idle_poll: Duration::from_secs(60),
            denied_backoff: Duration::from_secs(300),
        }
    }
}

/// 启动以来的上传情况。只有数量与类别。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UploadStatistics {
    pub requests: u64,
    pub stored: u64,
    pub duplicates: u64,
    pub dropped_by_tombstone: u64,
    pub rejected: u64,
    pub retried_later: u64,
    pub images_uploaded: u64,
    pub images_refused: u64,
    pub tombstones: u64,
    pub hub_erases: u64,
    pub failures: u64,
    /// 最近一次失败的类别。
    pub last_failure: Option<String>,
}

pub(super) struct Uploader {
    outbox: Arc<Outbox>,
    transport: Arc<dyn IngestTransport>,
    /// 清掉这台设备上一个时间段的其他副本。
    purge_copies: PurgeDevice,
    options: UploadOptions,
    /// 一轮上传与一次删除不同时进行，先来先做。
    round: tokio::sync::Mutex<RoundState>,
    new_records: Notify,
    retry: Notify,
    /// 停止：进行中的请求立即放弃。没有收到结论的记录留在发件箱里，下次重发时 Hub 会判重。
    stop: CancellationToken,
    statistics: Mutex<UploadStatistics>,
}

#[derive(Default)]
struct RoundState {
    consecutive_failures: u32,
    next_poll: Option<Instant>,
    /// 已经告诉 Hub 的墓碑编号。
    acknowledged: Option<i64>,
    has_restarted_stream: bool,
}

/// 一轮之后做什么。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Round {
    /// 发了一批，可能还有：马上再来。
    Again,
    /// 歇这么久，有新记录时提前开始。
    Idle(Duration),
    /// 失败了，歇这么久。有新记录也不提前，只有 [`Uploader::retry_now`] 能打断。
    BackOff(Duration),
    Stopped,
}

/// 这一轮没有做完的原因。
enum Failure {
    Stopped,
    Hub(TransportError),
    Outbox(OutboxError),
    /// 墓碑要清掉的副本没有清掉。
    Device,
}

impl From<TransportError> for Failure {
    fn from(error: TransportError) -> Self {
        Self::Hub(error)
    }
}

impl From<OutboxError> for Failure {
    fn from(error: OutboxError) -> Self {
        Self::Outbox(error)
    }
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Stopped => f.write_str("stopped"),
            Self::Hub(error) => error.fmt(f),
            Self::Outbox(error) => error.fmt(f),
            Self::Device => f.write_str("the device's copies of an erased range could not be deleted"),
        }
    }
}

/// 发出去的一条记录。
struct Sent {
    token: i64,
    kind: RecordKind,
    attempts: u32,
}

/// 再等也不用等得更短：防止时刻对不上时空转。
const MIN_REST: Duration = Duration::from_millis(50);

/// 缺图像的记录马上重发，连续几次还缺就照常退避。
const PROMPT_ATTEMPTS: u32 = 3;

/// Hub 的规则比这台设备的旧、要等它更新时给出的原因。它建议等一小时，更新之后不必等满：重新连上时马上再试。
const HUB_TOO_OLD: &str = "host_upgrade_required";

impl Uploader {
    pub fn new(
        outbox: Arc<Outbox>,
        transport: Arc<dyn IngestTransport>,
        purge_copies: PurgeDevice,
        options: UploadOptions,
        stop: CancellationToken,
    ) -> Self {
        Self {
            outbox,
            transport,
            purge_copies,
            options,
            round: tokio::sync::Mutex::default(),
            new_records: Notify::new(),
            retry: Notify::new(),
            stop,
            statistics: Mutex::default(),
        }
    }

    /// 一直上传，到停止为止。
    pub async fn run(&self) {
        let mut is_reconnected = true;
        loop {
            if std::mem::take(&mut is_reconnected)
                && let Err(error) = self.on_outbox(|outbox| outbox.stop_waiting_for(HUB_TOO_OLD)).await
            {
                tracing::error!(%error, "records refused by an older hub keep waiting");
            }
            let (wait, is_wakeable) = match self.run_once().await {
                Round::Again => continue,
                Round::Idle(wait) => (wait, true),
                Round::BackOff(wait) => (wait, false),
                Round::Stopped => return,
            };
            tokio::select! {
                () = self.stop.cancelled() => return,
                () = self.retry.notified() => is_reconnected = true,
                () = self.new_records.notified(), if is_wakeable => {}
                () = tokio::time::sleep(wait) => {}
            }
        }
    }

    /// 有新记录：闲着时马上开始一轮。
    pub fn notify(&self) {
        self.new_records.notify_one();
    }

    /// 连接刚刚恢复、系统刚刚唤醒：退避期间也马上再试。
    pub fn retry_now(&self) {
        self.retry.notify_one();
    }

    pub fn statistics(&self) -> UploadStatistics {
        self.count().clone()
    }

    fn count(&self) -> MutexGuard<'_, UploadStatistics> {
        self.statistics.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// 与上传互斥地删除一个时间段：先清发件箱，再由 `on_hub` 在 Hub 上删除。在 Hub 上没有删成时删除留着，由之后的每一轮补做。
    pub async fn erase<T, E>(
        &self,
        range: TimeRange,
        on_hub: impl Future<Output = Result<T, E>>,
    ) -> Result<T, EraseError<E>> {
        let _round = self.round.lock().await;
        let id = self.on_outbox(move |outbox| outbox.erase(range)).await?;
        // 这一次结束之后马上开始一轮：告诉 Hub 空出来的序号，或者补做这次删除。
        self.notify();
        let erased = tokio::select! {
            biased;
            () = self.stop.cancelled() => return Err(EraseError::Stopped),
            result = on_hub => result.map_err(EraseError::Hub)?,
        };
        self.count().hub_erases += 1;
        if let Some(id) = id
            && let Err(error) = self.on_outbox(move |outbox| outbox.mark_hub_erased(id)).await
        {
            // 已经删成了，之后再补做一次也无妨。
            tracing::error!(%error, "a finished deletion could not be marked as done");
        }
        Ok(erased)
    }

    // MARK: 一轮

    pub(super) async fn run_once(&self) -> Round {
        let mut state = self.round.lock().await;
        match self.cycle(&mut state).await {
            Ok(round) => {
                state.consecutive_failures = 0;
                round
            }
            Err(Failure::Stopped) => Round::Stopped,
            Err(failure) => {
                let mut wait = self.backoff(state.consecutive_failures);
                if let Failure::Hub(TransportError { error, retry_after }) = &failure {
                    wait = wait.max(retry_after.unwrap_or_default().min(MAX_POSTPONEMENT));
                    if error.code() == Some(ErrorCode::PermissionDenied) {
                        wait = wait.max(self.options.denied_backoff);
                    }
                }
                state.consecutive_failures = state.consecutive_failures.saturating_add(1);
                tracing::warn!(error = %failure, retry_in = wait.as_secs(), "uploading to the hub failed");
                let mut statistics = self.count();
                statistics.failures += 1;
                statistics.last_failure = Some(failure.to_string());
                Round::BackOff(wait)
            }
        }
    }

    async fn cycle(&self, state: &mut RoundState) -> Result<Round, Failure> {
        for erase in self.on_outbox(Outbox::pending_hub_erases).await? {
            self.call(self.transport.erase(erase.range)).await?;
            self.on_outbox(move |outbox| outbox.mark_hub_erased(erase.id)).await?;
            self.count().hub_erases += 1;
        }

        let UploadOptions { max_records, max_bytes, .. } = self.options;
        let takes_records = self.transport.takes_records();
        let (stream_id, acknowledged, records) = self
            .on_outbox(move |outbox| {
                let records = if takes_records { outbox.due(max_records, max_bytes)? } else { Vec::new() };
                Ok((outbox.stream_id(), outbox.tombstone_ack()?, records))
            })
            .await?;
        let is_poll_due = state.next_poll.is_none_or(|at| at <= Instant::now());
        if records.is_empty() && !is_poll_due && state.acknowledged == Some(acknowledged) {
            return self.rest(state).await;
        }

        // 去掉了图像的记录换了版本，下一轮再取。
        let mut is_unfinished = false;
        let mut ready = Vec::with_capacity(records.len());
        for record in records {
            match self.send_images(record).await? {
                Some(record) => ready.push(record),
                None => is_unfinished = true,
            }
        }

        let mut sent = HashMap::with_capacity(ready.len());
        let mut request = SubmitRequest {
            stream_id: stream_id.clone(),
            acknowledged_tombstone_seq: acknowledged,
            records: Vec::with_capacity(ready.len()),
            ..Default::default()
        };
        for Record { seq, token, kind, attempts, body, .. } in ready {
            sent.insert(seq, Sent { token, kind, attempts });
            request.records.push(StreamRecord { seq, body: Some(body), ..Default::default() });
        }
        is_unfinished |= !sent.is_empty();
        let response = self.call(self.transport.submit(request)).await;
        if let Err(Failure::Hub(error)) = &response
            && self.restart_foreign_stream(state, &stream_id, error).await?
        {
            return Ok(Round::Again);
        }
        let response = response?;
        self.count().requests += 1;
        self.settle(response.results, sent).await?;
        is_unfinished |= self.apply_tombstones(response.tombstones, acknowledged).await?;
        // 墓碑没有处理完时不记：下一轮再向 Hub 要一次。
        state.acknowledged = Some(acknowledged);
        state.next_poll = Some(Instant::now() + self.options.idle_poll);
        if is_unfinished { Ok(Round::Again) } else { self.rest(state).await }
    }

    /// 没有可以发的：歇到下一次询问墓碑，或最早一条的重试时刻。
    async fn rest(&self, state: &RoundState) -> Result<Round, Failure> {
        let poll = state.next_poll.map_or(Duration::ZERO, |at| at.saturating_duration_since(Instant::now()));
        if !self.transport.takes_records() {
            // Hub 更新时连接会断开一次，重新连上时由 `retry_now` 叫醒。
            return Ok(Round::Idle(poll.max(MIN_REST)));
        }
        let retry = self.on_outbox(Outbox::next_attempt).await?.map(|at| {
            let left = at.duration_since(self.outbox.now());
            Duration::try_from(left).unwrap_or_default()
        });
        Ok(Round::Idle(retry.map_or(poll, |retry| retry.min(poll)).max(MIN_REST)))
    }

    /// 把一条记录引用的图像送到 Hub。有发不出去的（Hub 不收、本机的文件丢失）时去掉那一张、留下其余的，返回 `None`。
    async fn send_images(&self, record: Record) -> Result<Option<Record>, Failure> {
        for image in record.images.iter().filter(|image| !image.is_uploaded) {
            let (sha256, content_type) = (&image.sha256, &image.content_type);
            if !self.call(self.transport.has_image(sha256, content_type)).await? {
                let name = sha256.clone();
                let refused = match self.on_outbox(move |outbox| Ok(outbox.image(&name))).await? {
                    None => Some("missing or damaged".to_owned()),
                    Some(data) => match self.call(self.transport.upload_image(sha256, content_type, data)).await? {
                        ImageUpload::Stored => None,
                        ImageUpload::Refused(reason) => Some(reason),
                    },
                };
                if let Some(reason) = refused {
                    tracing::error!(reason, "an image cannot be uploaded; its record is sent without it");
                    self.count().images_refused += 1;
                    let sha256 = sha256.clone();
                    self.on_outbox(move |outbox| outbox.drop_image(&record, &sha256)).await?;
                    return Ok(None);
                }
                self.count().images_uploaded += 1;
            }
            let sha256 = sha256.clone();
            self.on_outbox(move |outbox| outbox.mark_uploaded(&[sha256], true)).await?;
        }
        Ok(Some(record))
    }

    async fn settle(&self, results: Vec<RecordResult>, mut sent: HashMap<i64, Sent>) -> Result<(), Failure> {
        let now = self.outbox.now();
        let postponed =
            |wait: Duration, reason: String| Verdict::Postponed { until: now + wait.min(MAX_POSTPONEMENT), reason };
        let mut missing_images = Vec::new();
        let mut settlements = Vec::with_capacity(sent.len());
        {
            let mut statistics = self.count();
            for result in results {
                let Some(record) = sent.remove(&result.seq) else { continue };
                let verdict = match result.disposition.as_known() {
                    Some(Disposition::DISPOSITION_STORED) => {
                        statistics.stored += 1;
                        Verdict::Concluded
                    }
                    Some(Disposition::DISPOSITION_DUPLICATE) => {
                        statistics.duplicates += 1;
                        Verdict::Concluded
                    }
                    Some(Disposition::DISPOSITION_DROPPED_TOMBSTONE) => {
                        statistics.dropped_by_tombstone += 1;
                        Verdict::Concluded
                    }
                    Some(Disposition::DISPOSITION_REJECTED) => {
                        statistics.rejected += 1;
                        let (kind, reason) = (record.kind.as_str(), &result.reason);
                        tracing::error!(kind, reason, "the hub rejected a record for good");
                        Verdict::Rejected(if reason.is_empty() { "rejected".into() } else { result.reason })
                    }
                    Some(Disposition::DISPOSITION_RETRY_LATER) => {
                        statistics.retried_later += 1;
                        let is_prompt = !result.missing_blobs.is_empty() && record.attempts < PROMPT_ATTEMPTS;
                        missing_images.extend(result.missing_blobs);
                        let suggested = Duration::from_secs(result.retry_after_seconds.try_into().unwrap_or(0));
                        let wait =
                            if is_prompt { Duration::ZERO } else { self.backoff(record.attempts).max(suggested) };
                        postponed(wait, result.reason)
                    }
                    _ => postponed(self.backoff(record.attempts), "unknown_disposition".into()),
                };
                settlements.push(Settlement { seq: result.seq, token: record.token, verdict });
            }
        }
        settlements.extend(sent.into_iter().map(|(seq, record)| {
            let verdict = postponed(self.backoff(record.attempts), "no_result".into());
            Settlement { seq, token: record.token, verdict }
        }));
        self.on_outbox(move |outbox| {
            outbox.mark_uploaded(&missing_images, false)?;
            outbox.settle(&settlements)
        })
        .await?;
        Ok(())
    }

    /// 清掉这台设备上这些时间段的副本，再记下处理到的编号。返回有没有新的。
    async fn apply_tombstones(&self, mut tombstones: Vec<Tombstone>, acknowledged: i64) -> Result<bool, Failure> {
        tombstones.sort_by_key(|tombstone| tombstone.seq);
        let mut has_new = false;
        for tombstone in tombstones.into_iter().filter(|tombstone| tombstone.seq > acknowledged) {
            let start = tombstone.start_time.as_option().and_then(wire::from_timestamp);
            let end = tombstone.end_time.as_option().and_then(wire::from_timestamp);
            let (Some(start), Some(end)) = (start, end) else {
                tracing::error!("the hub sent a tombstone without a time range");
                continue;
            };
            let range = TimeRange::new(start, end);
            (self.purge_copies)(range).await.map_err(|_| Failure::Device)?;
            self.on_outbox(move |outbox| outbox.apply_tombstone(tombstone.seq, range)).await?;
            self.count().tombstones += 1;
            has_new = true;
        }
        Ok(has_new)
    }

    /// Hub 不收这个流、却认可这台设备：流属于它以前的身份（换了电脑、凭据丢失后重新登记）。
    /// 旧的流永远不会再被接受，记录换到一个新的流里接着发。
    async fn restart_foreign_stream(
        &self,
        state: &mut RoundState,
        stream_id: &str,
        error: &TransportError,
    ) -> Result<bool, Failure> {
        if error.error.code() != Some(ErrorCode::PermissionDenied) || state.has_restarted_stream {
            return Ok(false);
        }
        if self.call(self.transport.read_stream(stream_id)).await.is_err() {
            return Ok(false);
        }
        self.on_outbox(Outbox::restart_stream).await?;
        state.has_restarted_stream = true;
        tracing::warn!("the outbox belonged to an earlier identity of this device; it continues as a new stream");
        Ok(true)
    }

    // MARK: 工具

    /// 停止时放弃进行中的请求。发件箱的操作不放弃：它们很短，而且一旦开始就停不下来。
    async fn call<T>(&self, call: impl Future<Output = Result<T, TransportError>>) -> Result<T, Failure> {
        tokio::select! {
            biased;
            () = self.stop.cancelled() => Err(Failure::Stopped),
            result = call => Ok(result?),
        }
    }

    async fn on_outbox<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Outbox) -> Result<T, OutboxError> + Send + 'static,
    ) -> Result<T, OutboxError> {
        let outbox = self.outbox.clone();
        run_blocking(move || work(&outbox)).await
    }

    /// 指数退避，乘以一个随机的比例：很多设备同时重连时不挤在一起。
    fn backoff(&self, attempts: u32) -> Duration {
        let wait = self.options.min_backoff.saturating_mul(1 << attempts.min(20)).min(self.options.max_backoff);
        wait.mul_f64(rand::random_range(0.5..1.0))
    }
}
